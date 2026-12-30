//! Rust half of the matched comparison; see `benches/matched.zig`, which must
//! do identical work. Installed into the reference tree and built by
//! `tools/bench_matched.py`. The `_warm` rows need upstream's default-off
//! `shape-run-cache` feature, so they come from a second build and that build
//! prints nothing else.
use cosmic_text::{
    fontdb, Attrs, AttrsList, Buffer, Family, FontSystem, Metrics, Shaping, SwashCache,
    UnderlineStyle, Weight, Wrap,
};
use std::time::Instant;

const WARMUPS: usize = 5;
const ITERATIONS: usize = 100;
const FONTS: &str = "../../tests/fonts";
const COLR_FONT: &str = "/usr/share/fonts/google-noto-color-emoji-fonts/Noto-COLRv1.ttf";

fn sum(buffer: &Buffer) -> (usize, f32) {
    let (mut glyphs, mut width) = (0, 0.0f32);
    for run in buffer.layout_runs() {
        for g in run.glyphs {
            glyphs += 1;
            width += g.w;
        }
    }
    (glyphs, width)
}

#[derive(Default)]
struct Timer(Vec<u128>);

impl Timer {
    fn end(&mut self, i: usize, start: Instant, totals: (usize, f32)) {
        let elapsed = start.elapsed().as_nanos();
        std::hint::black_box(totals);
        if i >= WARMUPS {
            self.0.push(elapsed);
        }
    }

    fn report(mut self, name: &str, (glyphs, width): (usize, f32)) {
        self.0.sort();
        println!(
            "MATCHED {name} median_ns={} glyphs={glyphs} width_sum={width}",
            self.0[ITERATIONS / 2]
        );
    }
}

fn font_system() -> FontSystem {
    let mut db = fontdb::Database::new();
    db.load_fonts_dir(FONTS);
    db.set_sans_serif_family("Inter");
    FontSystem::new_with_locale_and_db("en-US".to_owned(), db)
}

fn inter() -> Attrs<'static> {
    Attrs::new().family(Family::Name("Inter"))
}

fn layout(fs: &mut FontSystem, name: &str, text: &str) {
    let mut timer = Timer::default();
    let mut totals = (0, 0.0);
    for i in 0..WARMUPS + ITERATIONS {
        let mut b = Buffer::new_empty(Metrics::new(10.0, 10.0));
        b.set_wrap(Wrap::Word);
        b.set_size(Some(80.0), None);
        b.set_text(text, &inter(), Shaping::Advanced, None);
        let start = Instant::now();
        b.shape_until_scroll(fs, false);
        totals = sum(&b);
        timer.end(i, start, totals);
    }
    timer.report(name, totals);
}

#[repr(C)]
struct MallInfo {
    arena: usize,
    ordblks: usize,
    smblks: usize,
    hblks: usize,
    hblkhd: usize,
    usmblks: usize,
    fsmblks: usize,
    uordblks: usize,
    fordblks: usize,
    keepcost: usize,
}

extern "C" {
    fn mallinfo2() -> MallInfo;
}

fn heap_in_use() -> usize {
    let info = unsafe { mallinfo2() };
    info.uordblks + info.hblkhd
}

fn held(fs: &mut FontSystem, name: &str, text: &str) {
    let before = heap_in_use();
    let mut b = Buffer::new_empty(Metrics::new(10.0, 10.0));
    b.set_wrap(Wrap::Word);
    b.set_size(Some(80.0), None);
    b.set_text(text, &inter(), Shaping::Advanced, None);
    b.shape_until_scroll(fs, false);
    let bytes = heap_in_use() - before;
    println!("HELD {name} bytes={bytes} glyphs={}", sum(&b).0);
}

fn resize(fs: &mut FontSystem, text: &str) {
    let mut b = Buffer::new_empty(Metrics::new(10.0, 10.0));
    b.set_wrap(Wrap::Word);
    b.set_size(Some(80.0), None);
    b.set_text(text, &inter(), Shaping::Advanced, None);
    b.shape_until_scroll(fs, false);
    let mut timer = Timer::default();
    let mut totals = (0, 0.0);
    for i in 0..WARMUPS + ITERATIONS {
        let start = Instant::now();
        b.set_size(Some(if i % 2 == 0 { 200.0 } else { 80.0 }), None);
        b.shape_until_scroll(fs, false);
        totals = sum(&b);
        timer.end(i, start, totals);
    }
    timer.report("resize", totals);
}

fn decoration_toggle(fs: &mut FontSystem) {
    let mut b = Buffer::new_empty(Metrics::new(14.0, 20.0));
    b.set_size(Some(600.0), None);
    let text = "The quick brown fox jumps over the lazy dog. ".repeat(8);
    b.set_text(&text, &inter(), Shaping::Advanced, None);
    b.shape_until_scroll(fs, false);
    let mut underline = inter();
    underline.text_decoration.underline = UnderlineStyle::Single;
    let mut timer = Timer::default();
    let mut totals = (0, 0.0);
    for i in 0..WARMUPS + ITERATIONS {
        let mut list = AttrsList::new(&inter());
        if i % 2 == 0 {
            list.add_span(0..20, &underline);
        }
        let start = Instant::now();
        b.lines[0].set_attrs_list(list);
        b.shape_until_scroll(fs, false);
        totals = sum(&b);
        timer.end(i, start, totals);
    }
    timer.report("decoration", totals);
}

fn load_fonts() {
    let mut timer = Timer::default();
    let mut totals = (0, 0.0);
    for i in 0..WARMUPS + ITERATIONS {
        let start = Instant::now();
        let fs = font_system();
        totals = (fs.db().len(), 0.0);
        timer.end(i, start, totals);
        drop(fs);
    }
    timer.report("load_fonts", totals);
}

fn raster(fs: &mut FontSystem, name: &str, attrs: &Attrs) {
    let text: String = ('!'..='~').collect();
    let mut b = Buffer::new_empty(Metrics::new(16.0, 20.0));
    b.set_text(&text, attrs, Shaping::Advanced, None);
    b.shape_until_scroll(fs, false);
    let keys: Vec<_> = b
        .layout_runs()
        .flat_map(|run| run.glyphs.iter())
        .map(|g| g.physical((0.0, 0.0), 1.0).cache_key)
        .collect();
    let mut cache = SwashCache::new();

    let mut timer = Timer::default();
    let mut totals = (0, 0.0);
    for i in 0..WARMUPS + ITERATIONS {
        let start = Instant::now();
        let images = keys
            .iter()
            .filter_map(|key| cache.get_image_uncached(fs, *key))
            .filter(|image| !image.data.is_empty())
            .count();
        totals = (images, 0.0);
        timer.end(i, start, totals);
    }
    timer.report(&format!("{name}_cold"), totals);

    let mut timer = Timer::default();
    for i in 0..WARMUPS + ITERATIONS {
        let start = Instant::now();
        let mut images = 0;
        for key in &keys {
            if let Some(image) = cache.get_image(fs, *key) {
                images += usize::from(!image.data.is_empty());
            }
        }
        totals = (images, 0.0);
        timer.end(i, start, totals);
    }
    timer.report(&format!("{name}_cached"), totals);
}

/// Whether upstream draws a COLRv1 emoji at all (`benches/extras.zig` times
/// cozmic's).
fn colr_v1() {
    let mut db = fontdb::Database::new();
    if db.load_font_file(COLR_FONT).is_err() {
        return;
    }
    let mut fs = FontSystem::new_with_locale_and_db("en-US".to_owned(), db);
    let mut b = Buffer::new_empty(Metrics::new(64.0, 64.0));
    b.set_text("😀", &Attrs::new().family(Family::Name("Noto Color Emoji")), Shaping::Advanced, None);
    b.shape_until_scroll(&mut fs, false);
    for g in b.layout_runs().flat_map(|run| run.glyphs.iter()) {
        let key = g.physical((0.0, 0.0), 1.0).cache_key;
        let visible = SwashCache::new()
            .get_image_uncached(&mut fs, key)
            .map_or(0, |image| image.data.iter().filter(|byte| **byte != 0).count());
        println!("COLRV1 glyph_id={} visible_bytes={visible}", g.glyph_id);
    }
}

fn main() {
    let mut fs = font_system();
    let latin = "The quick brown fox jumps over the lazy dog. ".repeat(100);
    let cases = [
        ("small", "Hello, world!".to_owned()),
        ("latin", latin.clone()),
        ("arabic", "مرحبا بالعالم ".repeat(100)),
        ("bidi", "Mixed English and العربية النص العربي text. ".repeat(50)),
        ("moby", std::fs::read_to_string("../../benches/data/moby.txt").unwrap()),
    ];
    #[cfg(feature = "shape-run-cache")]
    {
        for (name, text) in &cases {
            layout(&mut fs, &format!("{name}_warm"), text);
        }
        // Upstream has no `clear`; trimming twice with no grace empties it.
        fs.shape_run_cache.trim(0);
        fs.shape_run_cache.trim(0);
        held(&mut fs, "moby_and_cache", &cases[4].1);
        return;
    }
    #[allow(unreachable_code)]
    for (name, text) in &cases {
        layout(&mut fs, name, text);
    }
    held(&mut fs, "latin", &latin);
    held(&mut fs, "moby", &cases[4].1);
    resize(&mut fs, &latin);
    decoration_toggle(&mut fs);
    load_fonts();
    raster(&mut fs, "raster", &inter());
    raster(&mut fs, "raster_hinted", &Attrs::new().family(Family::Name("Fira Mono")).weight(Weight::MEDIUM));
    colr_v1();
}
