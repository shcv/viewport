//! Begin as a normal pointer sequence. A second contact on a drawing
//! cancels the provisional press and takes over until both fingers lift.
use super::{Event, Point, TouchPhase};

#[derive(Default)]
pub(super) struct Contacts {
    points: [Option<(u64, Point)>; 2],
    paired: bool,
    surface: bool,
}

pub(super) enum Step {
    Pointer(&'static str),
    Transform(Event<'static>),
    Ignore,
}

impl Contacts {
    pub fn empty(&self) -> bool { self.points == [None; 2] }

    pub fn update(&mut self, id: u64, phase: TouchPhase, point: Point, surface: bool) -> Step {
        use TouchPhase::*;
        if phase == Started {
            if self.empty() {
                self.points[0] = Some((id, point));
                self.surface = surface;
                self.paired = false;
                return Step::Pointer("down");
            }
            if self.surface && !self.paired && self.points[0].is_some_and(|(other, _)| other != id) {
                self.points[1] = Some((id, point));
                self.paired = true;
                return Step::Pointer("cancel");
            }
            return Step::Ignore;
        }
        let Some(i) = self.points.iter().position(|p| p.is_some_and(|(other,_)| other == id)) else {
            return Step::Ignore;
        };
        if phase == Ended || phase == Cancelled {
            self.points[i] = None;
            return if self.paired { Step::Ignore } else if phase == Ended { Step::Pointer("up") } else { Step::Pointer("cancel") };
        }
        let (_, old) = self.points[i].replace((id, point)).unwrap();
        if !self.paired { return Step::Pointer("move"); }
        let Some((_, other)) = self.points[1-i] else { return Step::Ignore };
        let span = |p: Point| (p.x - other.x).hypot(p.y - other.y).max(1.);
        Step::Transform(Event {
            x: (point.x + other.x) / 2., y: (point.y + other.y) / 2.,
            dx: (point.x - old.x) / 2., dy: (point.y - old.y) / 2.,
            zoom: span(point) / span(old), b: 1, ..Event::new("gesture")
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use TouchPhase::*;

    #[test]
    fn second_finger_cancels_and_neither_lift_clicks() {
        let mut contacts = Contacts::default();
        let mut send = |id, phase, x| contacts.update(id, phase, Point::new(x, 20.), true);
        assert!(matches!(send(1, Started, 0.), Step::Pointer("down")));
        assert!(matches!(send(2, Started, 10.), Step::Pointer("cancel")));
        let Step::Transform(e) = send(2, Moved, 20.) else { panic!() };
        assert_eq!((e.x,e.dx,e.zoom), (10.,5.,2.));
        assert!(matches!(send(1, Ended, 0.), Step::Ignore));
        assert!(matches!(send(2, Moved, 10.), Step::Ignore));
        assert!(matches!(send(2, Ended, 10.), Step::Ignore));
        assert!(matches!(send(1, Started, 0.), Step::Pointer("down")));
        assert!(matches!(send(1, Ended, 0.), Step::Pointer("up")));
        assert!(contacts.empty());
    }
}
