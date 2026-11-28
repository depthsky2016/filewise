#ifndef LLAMA_BRIDGE_H
#define LLAMA_BRIDGE_H
#include <stdbool.h>
typedef struct LBContext LBContext;
// Load model + context once. n_gpu_layers<0 = all on GPU. Returns NULL on failure.
LBContext *lb_load(const char *gguf_path, int n_ctx, int n_gpu_layers);
// Free context + model. Must run before process teardown whenever a model is loaded
// (ggml-metal asserts in its static destructor otherwise -> SIGABRT).
void lb_free(LBContext *c);
// Generate constrained by a GBNF grammar (greedy). Writes a null-terminated UTF-8 string into out (<= out_cap).
// Returns bytes written (excl NUL), or -1 on error.
// Not thread-safe: callers serialize (LocalLLM is an actor).
// Prompt prefixes are reused automatically: the bridge keeps up to 4 KV "prefix slots" keyed by token sequence,
// so a prompt that starts with an already-seen system + instruction part only prefills the remaining tokens.
// Output is identical to a full prefill when the prompt fits in one ubatch (<= n_ubatch = 512 tokens). Longer prompts are
// prefilled in several ubatches and prefix reuse moves the chunk boundaries, so a numerically near-tied token can flip.
int lb_generate(LBContext *c, const char *prompt, const char *gbnf, int max_tokens, char *out, int out_cap);
// Number of prompt tokens served from a prefix slot by the last lb_generate call (diagnostics / tests).
int lb_last_reused(const LBContext *c);
// 1 if the last lb_generate call did NOT end on an end-of-generation token (hit max_tokens, filled the output buffer,
// had no legal candidate, or failed to decode). The output may then stop mid-word or mid-UTF-8-character: callers should discard it.
int lb_last_truncated(const LBContext *c);
#endif
