//! File dialogs, and reading and writing, each on a thread of its own so that
//! the window goes on.
use serde::Deserialize;
use std::{fs, io::Write, path::{Path, PathBuf}};
use winit::window::Window;

#[derive(Deserialize)]
pub struct Kind { name: String, extensions: Vec<String> }

#[derive(Deserialize, PartialEq, Clone, Copy)]
#[serde(rename_all = "lowercase")]
pub enum What { Open, Save, Close, Copy, Paste, Select, Selected, Link, Notify, Title, Attention, Fullscreen }

#[derive(Deserialize)]
pub struct Request {
    pub id: u32,
    pub what: What,
    pub title: String,
    kinds: Vec<Kind>,
    many: bool,
    unread: bool,
    name: String,
    place: String,
    ask: bool,
    pub size: usize,
}

pub enum Outcome { File { place: String, data: Vec<u8>, last: bool }, Canceled, Failed(String) }
pub struct Answer { pub id: u32, pub outcome: Outcome }

impl Request {
    /// Call on the main thread, where macOS wants its dialogs.
    pub fn run(self, window: &Window, data: Vec<u8>, send: impl Fn(Answer) + Send + 'static) {
        let old = (!self.place.is_empty()).then(|| PathBuf::from(&self.place));
        if self.what == What::Save && !self.ask && let Some(path) = old {
            std::thread::spawn(move || send(Answer { id: self.id, outcome: saved(&path, &data) }));
            return;
        }
        let mut dialog = rfd::AsyncFileDialog::new().set_parent(window);
        if !self.title.is_empty() { dialog = dialog.set_title(&self.title); }
        for kind in &self.kinds { dialog = dialog.add_filter(&kind.name, &kind.extensions); }
        if let Some(dir) = old.as_deref().and_then(Path::parent) { dialog = dialog.set_directory(dir); }
        let old_name = old.as_deref().and_then(Path::file_name).and_then(|n| n.to_str());
        let name = if self.name.is_empty() { old_name.unwrap_or_default() } else { &self.name };
        if self.what == What::Save {
            if !name.is_empty() { dialog = dialog.set_file_name(name); }
            let chosen = dialog.save_file();
            std::thread::spawn(move || {
                let outcome = match pollster::block_on(chosen) {
                    Some(file) => saved(&with_extension(file.path(), &self.kinds), &data),
                    None => Outcome::Canceled,
                };
                send(Answer { id: self.id, outcome });
            });
            return;
        }
        let one = (!self.many).then(|| dialog.clone().pick_file());
        let many = self.many.then(|| dialog.pick_files());
        std::thread::spawn(move || {
            let paths: Vec<PathBuf> = pollster::block_on(async {
                match (one, many) {
                    (Some(one), _) => one.await.into_iter().collect::<Vec<_>>(),
                    (_, Some(many)) => many.await.unwrap_or_default(),
                    _ => Vec::new(),
                }
            }).iter().map(|f| f.path().to_owned()).collect();
            if paths.is_empty() { return send(Answer { id: self.id, outcome: Outcome::Canceled }); }
            let count = paths.len();
            for (i, path) in paths.into_iter().enumerate() {
                let outcome = opened(&path, !self.unread, i + 1 == count);
                let failed = matches!(outcome, Outcome::Failed(_));
                send(Answer { id: self.id, outcome });
                if failed { return; }
            }
        });
    }
}

fn place(path: &Path) -> Result<String, String> {
    path.to_str().map(str::to_owned).ok_or_else(|| format!("{}: this name is not Unicode", path.display()))
}

fn opened(path: &Path, read: bool, last: bool) -> Outcome {
    let data = if read { fs::read(path) } else { Ok(Vec::new()) };
    match (place(path), data) {
        (Ok(place), Ok(data)) => Outcome::File { place, data, last },
        (Err(e), _) => Outcome::Failed(e),
        (_, Err(e)) => Outcome::Failed(format!("{}: {e}", path.display())),
    }
}

fn saved(path: &Path, data: &[u8]) -> Outcome {
    match (place(path), write(path, data)) {
        (Ok(place), Ok(())) => Outcome::File { place, data: Vec::new(), last: true },
        (Err(e), _) => Outcome::Failed(e),
        (_, Err(e)) => Outcome::Failed(format!("{}: {e}", path.display())),
    }
}

/// Not every dialog adds what the user leaves out. If that would be another
/// file which is there already, nobody agreed to replace it.
fn with_extension(path: &Path, kinds: &[Kind]) -> PathBuf {
    let Some(extension) = kinds.first().and_then(|k| k.extensions.first()) else { return path.into() };
    let whole = path.with_extension(extension);
    if path.extension().is_some() || path.exists() || whole.exists() { path.into() } else { whole }
}

/// All of the file or none: a full disk or a crash leaves the old one.
fn write(path: &Path, data: &[u8]) -> std::io::Result<()> {
    // The file that a link names, and not the link.
    let path = &fs::canonicalize(path).unwrap_or_else(|_| path.into());
    let old = fs::metadata(path).ok();
    if old.as_ref().is_some_and(|m| m.permissions().readonly()) { return Err(std::io::ErrorKind::PermissionDenied.into()); }
    let dir = path.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new("."));
    let mut builder = tempfile::Builder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        builder.permissions(fs::Permissions::from_mode(0o666)); // Less what the user's umask takes.
    }
    // A folder where nothing new may be made can still have a file to change.
    let Ok(mut temp) = builder.tempfile_in(dir) else { return fs::write(path, data) };
    temp.write_all(data)?;
    if let Some(old) = old { fs::set_permissions(temp.path(), old.permissions())?; }
    temp.as_file().sync_all()?;
    temp.persist(path)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saving_replaces_all_or_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.txt");
        assert!(matches!(saved(&path, b"one"), Outcome::File { last: true, .. }));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&path, fs::Permissions::from_mode(0o640)).unwrap();
            let link = dir.path().join("link");
            std::os::unix::fs::symlink(&path, &link).unwrap();
            assert!(matches!(saved(&link, b"two"), Outcome::File { .. }));
            assert!(fs::symlink_metadata(&link).unwrap().is_symlink());
            assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o640);
            assert_eq!(fs::read(&path).unwrap(), b"two");
            fs::set_permissions(&path, fs::Permissions::from_mode(0o440)).unwrap();
            assert!(matches!(saved(&path, b"three"), Outcome::Failed(_)));
            assert_eq!(fs::read(&path).unwrap(), b"two");
        }
        assert!(matches!(saved(&dir.path().join("no/such"), b""), Outcome::Failed(_)));
        assert!(matches!(opened(&path, true, true), Outcome::File { data, .. } if !data.is_empty()));
        assert!(matches!(opened(&dir.path().join("none"), true, true), Outcome::Failed(_)));
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), if cfg!(unix) { 2 } else { 1 }, "nothing is left behind");
    }

    #[test]
    fn a_missing_extension_never_picks_another_file() {
        let dir = tempfile::tempdir().unwrap();
        let kinds = [Kind { name: "Text".into(), extensions: vec!["txt".into()] }];
        let path = dir.path().join("a");
        assert_eq!(with_extension(&path, &kinds), dir.path().join("a.txt"));
        assert_eq!(with_extension(&dir.path().join("a.md"), &kinds), dir.path().join("a.md"));
        fs::write(dir.path().join("a.txt"), "").unwrap();
        assert_eq!(with_extension(&path, &kinds), path);
    }
}
