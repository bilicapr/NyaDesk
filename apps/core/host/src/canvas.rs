// The pointer mapping must use exactly the rectangle that produced the pixels.
pub use nyadesk_core::capture::Canvas;

#[test]
fn bars() {
    for (w, h, x) in [(3840, 2160, 192), (2560, 1440, 128)] {
        let c = Canvas::fit(2560, 1600, w, h);
        assert_eq!(c.x, x);
        assert!(c.point(0., 0.5).is_none());
        assert!(c.point(1., 0.5).is_none());
        assert_eq!(Canvas::fit(1920, 1080, w, h).cw, w);
    }
}
