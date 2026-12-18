//! facecore — face detection, alignment and ArcFace embeddings.
//!
//! Two ONNX models from InsightFace's buffalo_l pack:
//!   det_10g.onnx  SCRFD-10G face detector (640×640 input, anchor-free, 5 landmarks)
//!   w600k_r50.onnx ArcFace R50 embedder (112×112 input, 512 numbers out)
//!
//! The pipeline is: letterbox to 640 → detect → pick the largest face → align its five landmarks to the
//! ArcFace template → embed → L2 normalise. Two faces are compared with a cosine similarity; the same
//! person is usually above 0.45, different people below 0.30.
//!
//! Everything runs on the CPU through ONNX Runtime: this machine is an Intel hackintosh with an NVIDIA
//! card, and Core ML cannot use that GPU.

pub mod ffi;

use anyhow::{anyhow, Result};
use image::{imageops, RgbImage};
use ort::session::builder::GraphOptimizationLevel;
use ort::session::Session;
use ort::value::Tensor;

/// `ort`'s error type is not `Send`, so it cannot go through `?` into `anyhow`; turn it into text here.
macro_rules! orttry {
    ($e:expr) => {
        $e.map_err(|e| anyhow!("{e}"))?
    };
}

/// The five-point template ArcFace was trained with, in a 112×112 crop.
const ARCFACE_TEMPLATE: [[f32; 2]; 5] = [
    [38.2946, 51.6963],
    [73.5318, 51.5014],
    [56.0252, 71.7366],
    [41.5493, 92.3655],
    [70.7299, 92.2041],
];

const DET_SIZE: usize = 640;
const EMBED_SIZE: usize = 112;

/// One detected face: box in source pixels, detector score, five landmarks in source pixels.
#[derive(Clone, Debug)]
pub struct Face {
    pub x1: f32,
    pub y1: f32,
    pub x2: f32,
    pub y2: f32,
    pub score: f32,
    pub landmarks: [[f32; 2]; 5],
}

impl Face {
    pub fn width(&self) -> f32 { (self.x2 - self.x1).max(0.0) }
    pub fn height(&self) -> f32 { (self.y2 - self.y1).max(0.0) }
    pub fn area(&self) -> f32 { self.width() * self.height() }
}

pub struct FaceEngine {
    detector: Session,
    embedder: Session,
    threads: usize,
}

impl FaceEngine {
    /// Load both models. `threads` is the number of CPU threads ONNX Runtime may use.
    pub fn new(det_path: &str, rec_path: &str, threads: usize) -> Result<Self> {
        let detector = Self::open(det_path, threads)
            .map_err(|e| anyhow!("cannot load {det_path}: {e}"))?;
        let embedder = Self::open(rec_path, threads)
            .map_err(|e| anyhow!("cannot load {rec_path}: {e}"))?;
        Ok(Self { detector, embedder, threads })
    }

    /// One session with full graph optimisation and parallel kernels, the fastest CPU setup ORT offers.
    fn open(path: &str, threads: usize) -> std::result::Result<Session, ort::Error> {
        let builder = Session::builder()?
            .with_optimization_level(GraphOptimizationLevel::Level3)?
            .with_parallel_execution(true)?
            .with_intra_threads(threads)?;
        builder.commit_from_file(path)
    }

    pub fn threads(&self) -> usize { self.threads }

    /// All faces in the image, largest first.
    pub fn detect(&mut self, image: &RgbImage) -> Result<Vec<Face>> {
        let (w, h) = (image.width() as f32, image.height() as f32);
        let scale = (DET_SIZE as f32 / w).min(DET_SIZE as f32 / h);
        let new_w = (w * scale).round().max(1.0) as u32;
        let new_h = (h * scale).round().max(1.0) as u32;
        let resized = imageops::resize(image, new_w, new_h, imageops::FilterType::Triangle);
        let pad_x = (DET_SIZE as u32 - new_w) / 2;
        let pad_y = (DET_SIZE as u32 - new_h) / 2;

        /* SCRFD wants a 640×640 RGB tensor with (x − 127.5) / 128. */
        let mut input = vec![0f32; 3 * DET_SIZE * DET_SIZE];
        for y in 0..new_h {
            for x in 0..new_w {
                let p = resized.get_pixel(x, y);
                let i = ((y as usize + pad_y as usize) * DET_SIZE) + (x as usize + pad_x as usize);
                input[i] = (p[0] as f32 - 127.5) / 128.0;
                input[DET_SIZE * DET_SIZE + i] = (p[1] as f32 - 127.5) / 128.0;
                input[2 * DET_SIZE * DET_SIZE + i] = (p[2] as f32 - 127.5) / 128.0;
            }
        }

        let tensor = orttry!(Tensor::from_array(([1usize, 3, DET_SIZE, DET_SIZE], input)));
        let outputs = orttry!(self.detector.run(ort::inputs!["input.1" => tensor]));

        /* The detector returns three strides, each with scores, boxes and landmarks. */
        let mut faces = Vec::new();
        for (index, stride) in [8usize, 16, 32].into_iter().enumerate() {
            let scores = orttry!(outputs[index].try_extract_tensor::<f32>()).1.to_vec();
            let boxes = orttry!(outputs[index + 3].try_extract_tensor::<f32>()).1.to_vec();
            let kps = orttry!(outputs[index + 6].try_extract_tensor::<f32>()).1.to_vec();
            let cols = DET_SIZE / stride;
            let rows = DET_SIZE / stride;
            let anchors = 2usize;

            for row in 0..rows {
                for col in 0..cols {
                    for anchor in 0..anchors {
                        let at = (row * cols + col) * anchors + anchor;
                        let score = scores[at];
                        if score < 0.5 {
                            continue;
                        }
                        let cx = (col as f32 + 0.5) * stride as f32;
                        let cy = (row as f32 + 0.5) * stride as f32;
                        let b = &boxes[at * 4..at * 4 + 4];
                        let mut x1 = cx - b[0] * stride as f32;
                        let mut y1 = cy - b[1] * stride as f32;
                        let mut x2 = cx + b[2] * stride as f32;
                        let mut y2 = cy + b[3] * stride as f32;
                        let mut landmarks = [[0f32; 2]; 5];
                        for k in 0..5 {
                            let dx = kps[at * 10 + k * 2];
                            let dy = kps[at * 10 + k * 2 + 1];
                            landmarks[k] = [cx + dx * stride as f32, cy + dy * stride as f32];
                        }

                        /* Undo the letterbox: back to source pixels. */
                        x1 = (x1 - pad_x as f32) / scale;
                        y1 = (y1 - pad_y as f32) / scale;
                        x2 = (x2 - pad_x as f32) / scale;
                        y2 = (y2 - pad_y as f32) / scale;
                        for point in landmarks.iter_mut() {
                            point[0] = (point[0] - pad_x as f32) / scale;
                            point[1] = (point[1] - pad_y as f32) / scale;
                        }
                        faces.push(Face { x1, y1, x2, y2, score, landmarks });
                    }
                }
            }
        }

        nms(&mut faces, 0.4);
        faces.sort_by(|a, b| b.area().partial_cmp(&a.area()).unwrap_or(std::cmp::Ordering::Equal));
        Ok(faces)
    }

    /// The 512-number embedding of one face, L2 normalised.
    pub fn embed(&mut self, image: &RgbImage, face: &Face) -> Result<Vec<f32>> {
        let crop = align(image, &face.landmarks);
        let mut input = vec![0f32; 3 * EMBED_SIZE * EMBED_SIZE];
        for y in 0..EMBED_SIZE {
            for x in 0..EMBED_SIZE {
                let p = crop.get_pixel(x as u32, y as u32);
                let i = y * EMBED_SIZE + x;
                input[i] = (p[0] as f32 - 127.5) / 127.5;
                input[EMBED_SIZE * EMBED_SIZE + i] = (p[1] as f32 - 127.5) / 127.5;
                input[2 * EMBED_SIZE * EMBED_SIZE + i] = (p[2] as f32 - 127.5) / 127.5;
            }
        }
        let tensor = orttry!(Tensor::from_array(([1usize, 3, EMBED_SIZE, EMBED_SIZE], input)));
        let outputs = orttry!(self.embedder.run(ort::inputs!["input.1" => tensor]));
        let mut vector = orttry!(outputs[0].try_extract_tensor::<f32>()).1.to_vec();
        l2_normalise(&mut vector);
        Ok(vector)
    }

    /// Detect the largest face and embed it in one call. `None` when no face is found.
    pub fn embed_largest(&mut self, image: &RgbImage) -> Result<Option<(Face, Vec<f32>)>> {
        let faces = self.detect(image)?;
        let Some(face) = faces.into_iter().next() else { return Ok(None) };
        let vector = self.embed(image, &face)?;
        Ok(Some((face, vector)))
    }
}

/// Cosine similarity of two embeddings. 1.0 is the same vector, 0.0 is unrelated.
pub fn cosine(a: &[f32], b: &[f32]) -> f32 {
    let mut dot = 0f32;
    let mut na = 0f32;
    let mut nb = 0f32;
    for i in 0..a.len().min(b.len()) {
        dot += a[i] * b[i];
        na += a[i] * a[i];
        nb += b[i] * b[i];
    }
    if na == 0.0 || nb == 0.0 { return 0.0 }
    dot / (na.sqrt() * nb.sqrt())
}

fn l2_normalise(vector: &mut [f32]) {
    let norm = vector.iter().map(|v| v * v).sum::<f32>().sqrt();
    if norm > 0.0 {
        for value in vector.iter_mut() {
            *value /= norm;
        }
    }
}

/// Greedy non-maximum suppression on the boxes.
fn nms(faces: &mut Vec<Face>, threshold: f32) {
    faces.sort_by(|a, b| b.score.partial_cmp(&a.score).unwrap_or(std::cmp::Ordering::Equal));
    let mut keep: Vec<Face> = Vec::new();
    for face in faces.drain(..) {
        if keep.iter().all(|other| iou(&face, other) < threshold) {
            keep.push(face);
        }
    }
    *faces = keep;
}

fn iou(a: &Face, b: &Face) -> f32 {
    let x1 = a.x1.max(b.x1);
    let y1 = a.y1.max(b.y1);
    let x2 = a.x2.min(b.x2);
    let y2 = a.y2.min(b.y2);
    let inter = (x2 - x1).max(0.0) * (y2 - y1).max(0.0);
    let union = a.area() + b.area() - inter;
    if union <= 0.0 { 0.0 } else { inter / union }
}

/// Warp the face to the 112×112 ArcFace crop with the similarity transform that maps its five landmarks
/// onto the template (Umeyama, as InsightFace does).
fn align(image: &RgbImage, landmarks: &[[f32; 2]; 5]) -> RgbImage {
    let (m, _) = similarity(landmarks, &ARCFACE_TEMPLATE);
    let mut out = RgbImage::new(EMBED_SIZE as u32, EMBED_SIZE as u32);
    let (w, h) = (image.width() as i32, image.height() as i32);
    for y in 0..EMBED_SIZE as i32 {
        for x in 0..EMBED_SIZE as i32 {
            /* Inverse of the forward transform: template pixel → source pixel. */
            let sx = m[0] * x as f32 + m[1] * y as f32 + m[2];
            let sy = m[3] * x as f32 + m[4] * y as f32 + m[5];
            let pixel = bilinear(image, sx, sy, w, h);
            out.put_pixel(x as u32, y as u32, pixel);
        }
    }
    out
}

fn bilinear(image: &RgbImage, x: f32, y: f32, w: i32, h: i32) -> image::Rgb<u8> {
    let x = x.clamp(0.0, (w - 1) as f32);
    let y = y.clamp(0.0, (h - 1) as f32);
    let x0 = x.floor() as i32;
    let y0 = y.floor() as i32;
    let x1 = (x0 + 1).min(w - 1);
    let y1 = (y0 + 1).min(h - 1);
    let fx = x - x0 as f32;
    let fy = y - y0 as f32;
    let p00 = image.get_pixel(x0 as u32, y0 as u32);
    let p10 = image.get_pixel(x1 as u32, y0 as u32);
    let p01 = image.get_pixel(x0 as u32, y1 as u32);
    let p11 = image.get_pixel(x1 as u32, y1 as u32);
    let mut out = [0u8; 3];
    for c in 0..3 {
        let top = p00[c] as f32 * (1.0 - fx) + p10[c] as f32 * fx;
        let bottom = p01[c] as f32 * (1.0 - fx) + p11[c] as f32 * fx;
        out[c] = (top * (1.0 - fy) + bottom * fy).round().clamp(0.0, 255.0) as u8;
    }
    image::Rgb(out)
}

/// Similarity transform (rotation, uniform scale, translation) that maps `src` onto `dst`.
/// Returns the 2×3 matrix as [a, b, tx, c, d, ty].
fn similarity(src: &[[f32; 2]; 5], dst: &[[f32; 2]; 5]) -> ([f32; 6], f32) {
    let n = src.len() as f32;
    let mut src_mean = [0f32; 2];
    let mut dst_mean = [0f32; 2];
    for i in 0..src.len() {
        src_mean[0] += src[i][0] / n;
        src_mean[1] += src[i][1] / n;
        dst_mean[0] += dst[i][0] / n;
        dst_mean[1] += dst[i][1] / n;
    }

    /* Covariance terms of the two point sets. */
    let mut a = 0f32;
    let mut b = 0f32;
    let mut src_var = 0f32;
    for i in 0..src.len() {
        let sx = src[i][0] - src_mean[0];
        let sy = src[i][1] - src_mean[1];
        let dx = dst[i][0] - dst_mean[0];
        let dy = dst[i][1] - dst_mean[1];
        a += sx * dx + sy * dy;
        b += sx * dy - sy * dx;
        src_var += sx * sx + sy * sy;
    }
    src_var /= n;
    let scale = if src_var > 0.0 { (a * a + b * b).sqrt() / (n * src_var) } else { 1.0 };
    let cos = a / (a * a + b * b).sqrt().max(1e-9);
    let sin = b / (a * a + b * b).sqrt().max(1e-9);
    let m0 = scale * cos;
    let m1 = -scale * sin;
    let m3 = scale * sin;
    let m4 = scale * cos;
    let m2 = dst_mean[0] - (m0 * src_mean[0] + m1 * src_mean[1]);
    let m5 = dst_mean[1] - (m3 * src_mean[0] + m4 * src_mean[1]);
    ([m0, m1, m2, m3, m4, m5], scale)
}

/// Load an image from disk as RGB.
pub fn load_rgb(path: &str) -> Result<RgbImage> {
    let image = image::open(path).map_err(|e| anyhow!("cannot open {path}: {e}"))?;
    Ok(image.to_rgb8())
}
