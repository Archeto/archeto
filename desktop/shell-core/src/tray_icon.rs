//! The menu-bar glyph: the Archeto mark, rasterized at startup from the
//! dashboard's brand SVG.
//!
//! macOS menu-bar icons are *template images*: black pixels whose alpha is the
//! shape, which the system tints for light/dark mode and the highlighted state.
//! The mark is four straight-edged polygons, so filling them here needs no
//! second copy of the artwork and no image-decoding feature in the Tauri crate.

/// Side of the glyph in pixels; 44 is a 22 pt menu-bar icon at @2x.
pub const SIZE: u32 = 44;

/// The mark itself, the same file the dashboard serves.
const MARK_SVG: &str = include_str!("../../../apps/archeto_web/priv/static/brand/archeto-mark.svg");

/// Clear space left and right of the mark, in pixels at [`SIZE`].
const PAD: f32 = 2.0;

/// Coverage samples per pixel side (anti-aliasing).
const SAMPLES: u32 = 8;

type Polygon = Vec<(f32, f32)>;

/// `size`×`size` RGBA, every colour channel 0 (black), alpha the shape.
pub fn template_rgba(size: u32) -> Vec<u8> {
    let (width, height, shapes) = parse_mark(MARK_SVG);
    let pad = PAD * size as f32 / SIZE as f32;
    let scale = (size as f32 - 2.0 * pad) / width.max(height);
    let left = (size as f32 - width * scale) / 2.0;
    let top = (size as f32 - height * scale) / 2.0;
    let mut out = Vec::with_capacity((size * size * 4) as usize);
    for y in 0..size {
        for x in 0..size {
            let mut hits = 0;
            for sy in 0..SAMPLES {
                for sx in 0..SAMPLES {
                    let px = x as f32 + (sx as f32 + 0.5) / SAMPLES as f32;
                    let py = y as f32 + (sy as f32 + 0.5) / SAMPLES as f32;
                    let point = ((px - left) / scale, (py - top) / scale);
                    hits += u32::from(shapes.iter().any(|s| contains(s, point)));
                }
            }
            out.extend_from_slice(&[0, 0, 0, (hits * 255 / (SAMPLES * SAMPLES)) as u8]);
        }
    }
    out
}

/// The viewBox size and filled polygons of the brand SVG. Only the `M`, `H`,
/// `L` and `Z` commands the mark uses are understood; anything else panics, and
/// the unit tests parse the committed file.
fn parse_mark(svg: &str) -> (f32, f32, Vec<Polygon>) {
    let view_box: Vec<f32> = attribute_values(svg, " viewBox=\"")
        .next()
        .expect("brand mark has a viewBox")
        .split_whitespace()
        .map(number)
        .collect();
    let shapes = attribute_values(svg, " d=\"").map(parse_path).collect();
    (view_box[2], view_box[3], shapes)
}

fn attribute_values<'a>(svg: &'a str, opening: &'a str) -> impl Iterator<Item = &'a str> {
    svg.split(opening)
        .skip(1)
        .filter_map(|rest| rest.split('"').next())
}

fn parse_path(d: &str) -> Polygon {
    let mut points = Polygon::new();
    let mut rest = d.trim();
    while let Some(command) = rest.chars().next() {
        let end = rest[1..]
            .find(|c: char| c.is_ascii_alphabetic())
            .map_or(rest.len(), |i| i + 1);
        let args: Vec<f32> = rest[1..end].split_whitespace().map(number).collect();
        match (command, args.as_slice()) {
            ('M' | 'L', &[x, y]) => points.push((x, y)),
            ('H', &[x]) => {
                let y = points.last().expect("H follows a point").1;
                points.push((x, y));
            }
            ('Z', []) => {}
            _ => panic!("unsupported path command in the brand mark: {d}"),
        }
        rest = &rest[end..];
    }
    points
}

fn number(s: &str) -> f32 {
    s.parse().expect("a number in the brand mark")
}

/// Even-odd point-in-polygon.
fn contains(polygon: &[(f32, f32)], (x, y): (f32, f32)) -> bool {
    let mut inside = false;
    let mut previous = polygon[polygon.len() - 1];
    for &(cx, cy) in polygon {
        let (px, py) = previous;
        if (cy > y) != (py > y) && x < cx + (y - cy) / (py - cy) * (px - cx) {
            inside = !inside;
        }
        previous = (cx, cy);
    }
    inside
}

#[cfg(test)]
mod tests {
    use super::*;

    fn alpha(img: &[u8], size: u32, x: u32, y: u32) -> u8 {
        img[((y * size + x) * 4 + 3) as usize]
    }

    /// Alpha of the pixel holding a point given in the brand SVG's coordinates
    /// (340x250, fitted to the canvas width less the padding, centred).
    fn at(img: &[u8], x: f32, y: f32) -> u8 {
        let scale = (SIZE as f32 - 4.0) / 340.0;
        let top = (SIZE as f32 - 250.0 * scale) / 2.0;
        alpha(
            img,
            SIZE,
            (2.0 + x * scale) as u32,
            (top + y * scale) as u32,
        )
    }

    #[test]
    fn is_a_black_rgba_image_of_the_requested_size() {
        let img = template_rgba(SIZE);
        assert_eq!(img.len(), (SIZE * SIZE * 4) as usize);
        assert!(img.chunks(4).all(|px| px[..3] == [0, 0, 0]));
    }

    #[test]
    fn draws_the_four_shapes_of_the_brand_mark_with_the_a_between_them() {
        let img = template_rgba(SIZE);
        assert_eq!(at(&img, 170.0, 35.0), 255, "top chevron");
        assert_eq!(at(&img, 55.0, 225.0), 255, "left foot");
        assert_eq!(at(&img, 285.0, 225.0), 255, "right foot");
        assert_eq!(at(&img, 170.0, 226.0), 255, "bottom bar");
        assert_eq!(at(&img, 170.0, 144.0), 0, "counter of the A");
        assert!(at(&img, 100.0, 144.0) < 64, "gap under the chevron");
        assert_eq!(alpha(&img, SIZE, 0, 0), 0, "corner");
    }

    #[test]
    fn scales_to_other_sizes() {
        let img = template_rgba(22);
        assert_eq!(img.len(), 22 * 22 * 4);
        assert!(img.chunks(4).any(|px| px[3] > 0));
    }

    #[test]
    fn reads_every_path_of_the_brand_svg() {
        let (width, height, shapes) = parse_mark(MARK_SVG);
        assert_eq!((width, height), (340.0, 250.0));
        assert_eq!(shapes.len(), 4);
        assert_eq!(
            shapes[3],
            [
                (132.0, 200.0),
                (208.0, 200.0),
                (234.0, 250.0),
                (106.0, 250.0)
            ]
        );
    }
}
