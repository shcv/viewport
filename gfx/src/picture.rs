//! Textures for the pictures that an app supplies, each with smaller copies so
//! that it also looks good when it is shown small.
use std::collections::HashMap;

pub(crate) struct Pictures {
    layout: wgpu::BindGroupLayout,
    sampler: wgpu::Sampler,
    /// For boxes that are no picture, and pictures that are gone.
    blank: wgpu::BindGroup,
    all: HashMap<u32, (u32, wgpu::BindGroup)>,
}

impl Pictures {
    pub fn new(device: &wgpu::Device, queue: &wgpu::Queue, layout: &wgpu::BindGroupLayout) -> Self {
        let sampler = device.create_sampler(&wgpu::SamplerDescriptor {
            mag_filter: wgpu::FilterMode::Linear,
            min_filter: wgpu::FilterMode::Linear,
            mipmap_filter: wgpu::MipmapFilterMode::Linear,
            ..Default::default()
        });
        let blank = upload(device, queue, layout, &sampler, 1, 1, vec![0; 4]);
        Self { layout: layout.clone(), sampler, blank, all: HashMap::new() }
    }

    pub fn revision(&self, id: u32) -> Option<u32> { self.all.get(&id).map(|p| p.0) }

    pub fn keep(&mut self, keep: impl Fn(u32) -> bool) { self.all.retain(|id, _| keep(*id)); }

    pub fn group(&self, id: Option<u32>) -> &wgpu::BindGroup {
        id.and_then(|id| self.all.get(&id)).map_or(&self.blank, |p| &p.1)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn set(&mut self, device: &wgpu::Device, queue: &wgpu::Queue, id: u32, revision: u32, width: u32, height: u32, pixels: &[u8]) {
        let most = device.limits().max_texture_dimension_2d;
        let (mut w, mut h) = (width, height);
        let mut data = premultiplied(pixels);
        while w.max(h) > most { (data, w, h) = halved(&data, w, h); }
        let group = upload(device, queue, &self.layout, &self.sampler, w, h, data);
        self.all.insert(id, (revision, group));
    }
}

fn upload(
    device: &wgpu::Device, queue: &wgpu::Queue, layout: &wgpu::BindGroupLayout, sampler: &wgpu::Sampler,
    mut w: u32, mut h: u32, mut data: Vec<u8>,
) -> wgpu::BindGroup {
    let levels = w.max(h).ilog2() + 1;
    let size = wgpu::Extent3d { width: w, height: h, depth_or_array_layers: 1 };
    let texture = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("picture"),
        size,
        mip_level_count: levels,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
        view_formats: &[],
    });
    for level in 0..levels {
        if level > 0 { (data, w, h) = halved(&data, w, h); }
        queue.write_texture(
            wgpu::TexelCopyTextureInfo { mip_level: level, ..texture.as_image_copy() },
            &data,
            wgpu::TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(w * 4), rows_per_image: None },
            wgpu::Extent3d { width: w, height: h, depth_or_array_layers: 1 },
        );
    }
    device.create_bind_group(&wgpu::BindGroupDescriptor {
        label: Some("picture"),
        layout,
        entries: &[
            wgpu::BindGroupEntry { binding: 0, resource: wgpu::BindingResource::TextureView(&texture.create_view(&Default::default())) },
            wgpu::BindGroupEntry { binding: 1, resource: wgpu::BindingResource::Sampler(sampler) },
        ],
    })
}

fn premultiplied(pixels: &[u8]) -> Vec<u8> {
    let mut out = pixels.to_vec();
    for p in out.chunks_exact_mut(4).filter(|p| p[3] != 255) {
        let a = u32::from(p[3]);
        for c in &mut p[..3] { *c = ((u32::from(*c) * a + 127) / 255) as u8; }
    }
    out
}

/// Half the size, as the mean of four pixels. An odd last one counts twice.
fn halved(data: &[u8], w: u32, h: u32) -> (Vec<u8>, u32, u32) {
    let (nw, nh) = ((w / 2).max(1), (h / 2).max(1));
    let (w, h) = (w as usize, h as usize);
    let mut out = Vec::with_capacity(nw as usize * nh as usize * 4);
    for y in 0..nh as usize {
        let rows = [y * 2, (y * 2 + 1).min(h - 1)].map(|y| &data[y * w * 4..][..w * 4]);
        for x in 0..nw as usize {
            let (a, b) = (x * 8, (x * 2 + 1).min(w - 1) * 4);
            for c in 0..4 {
                let sum: u32 = rows.iter().map(|r| u32::from(r[a + c]) + u32::from(r[b + c])).sum();
                out.push(((sum + 2) / 4) as u8);
            }
        }
    }
    (out, nw, nh)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn halves_of_any_size() {
        // A clear pixel must not darken what is beside it.
        let two = premultiplied(&[200, 100, 0, 255, 255, 255, 255, 0]);
        assert_eq!(halved(&two, 2, 1), (vec![100, 50, 0, 128], 1, 1));
        let (data, w, h) = halved(&[8; 5 * 3 * 4], 5, 3);
        assert_eq!((data, w, h), (vec![8; 2 * 4], 2, 1));
        assert_eq!(halved(&[8; 4 * 7], 1, 7).1, 1);
    }
}
