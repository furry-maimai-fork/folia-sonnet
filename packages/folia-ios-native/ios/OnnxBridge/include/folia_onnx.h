#ifndef FOLIA_ONNX_H
#define FOLIA_ONNX_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Opaque handles owned by this bridge; Swift only keeps their pointers. */
typedef struct FoliaOrtSession FoliaOrtSession;
typedef struct FoliaBeatResult FoliaBeatResult;
typedef struct FoliaStemResult FoliaStemResult;

/* Progress stages reported by the beat and stem runners. */
#define FOLIA_PROGRESS_STAGE_MEL 0
#define FOLIA_PROGRESS_STAGE_INFER 1
#define FOLIA_PROGRESS_STAGE_SEPARATE 2

/* Model kinds passed to folia_ort_create_session. */
#define FOLIA_MODEL_BEAT_THIS 0
#define FOLIA_MODEL_SCNET 1

typedef struct FoliaBeatPoint {
    double time;
    float confidence;
    int32_t downbeat;
} FoliaBeatPoint;

typedef int32_t (*folia_cancel_cb)(void *context);
typedef void (*folia_progress_cb)(void *context, int32_t stage, double fraction);
typedef void (*folia_beat_chunk_cb)(void *context, const FoliaBeatPoint *beats, size_t count,
                                    double until_seconds);

/* Creates an ONNX Runtime session for beat_this or SCNet. Returns 0 on success. */
int32_t folia_ort_create_session(const char *model_path, int32_t kind, int32_t threads,
                                 int32_t optimize_all, int32_t disable_mem_pattern,
                                 int32_t disable_cpu_arena, FoliaOrtSession **out_session,
                                 char **out_error);
void folia_ort_release_session(FoliaOrtSession *session);
void folia_ort_free_error(char *error);

/* beat_this: 22050 Hz mono -> 128-bin log-mel -> chunked ONNX inference -> beat peaks. */
int32_t folia_beat_analyze(FoliaOrtSession *session, const float *mono, size_t count,
                           folia_cancel_cb cancelled, folia_progress_cb progress,
                           folia_beat_chunk_cb on_chunk, void *context,
                           FoliaBeatResult **out_result, char **out_error);
size_t folia_beat_result_count(const FoliaBeatResult *result);
const FoliaBeatPoint *folia_beat_result_beats(const FoliaBeatResult *result);
size_t folia_beat_result_frames(const FoliaBeatResult *result);
double folia_beat_result_fps(const FoliaBeatResult *result);
int32_t folia_beat_result_cancelled(const FoliaBeatResult *result);
void folia_beat_result_free(FoliaBeatResult *result);

/*
 * SCNet: 44100 Hz stereo -> 11 s STFT windows -> ONNX inference -> iSTFT stems.
 * Stem indices match the model output: 0 drums, 1 bass, 2 other, 3 vocals.
 * wanted_mask uses one bit per stem. The sample range is [from_sample, to_sample).
 */
int32_t folia_scnet_separate(FoliaOrtSession *session, const float *left, const float *right,
                             size_t count, size_t from_sample, size_t to_sample,
                             uint32_t wanted_mask, folia_cancel_cb cancelled,
                             folia_progress_cb progress, void *context,
                             FoliaStemResult **out_result, char **out_error);
const float *folia_stem_result_left(const FoliaStemResult *result, int32_t stem);
const float *folia_stem_result_right(const FoliaStemResult *result, int32_t stem);
size_t folia_stem_result_length(const FoliaStemResult *result);
int32_t folia_stem_result_cancelled(const FoliaStemResult *result);
void folia_stem_result_free(FoliaStemResult *result);

#ifdef __cplusplus
}
#endif

#endif
