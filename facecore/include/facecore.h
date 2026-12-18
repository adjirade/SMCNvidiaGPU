// facecore.h — C interface of the Rust face library (see src/ffi.rs).
#ifndef FACECORE_H
#define FACECORE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct FaceEngine FaceEngine;

// Load ONNX Runtime from a dylib path. 0 = ok, -1 = failed.
int fc_init(const char *dylib_path);

// Load the detector and embedder models. NULL on failure.
FaceEngine *fc_engine_new(const char *detector_path, const char *embedder_path, uint32_t threads);

void fc_engine_free(FaceEngine *engine);

// Detect the largest face in a BGRA frame and write its 512-number embedding to out.
// Returns 1 = embedded, 0 = no face, -1 = error. out_score / out_box (x1,y1,x2,y2) /
// out_landmarks (10 floats: left eye, right eye, nose, left mouth, right mouth) may be NULL.
int fc_embed_largest(FaceEngine *engine, const uint8_t *bgra, uint32_t width, uint32_t height,
                     uint32_t bytes_per_row, float *out, uint32_t out_len,
                     float *out_score, float *out_box, float *out_landmarks);

// Cosine similarity of two embeddings (same length).
float fc_cosine(const float *a, const float *b, uint32_t len);

#ifdef __cplusplus
}
#endif

#endif
