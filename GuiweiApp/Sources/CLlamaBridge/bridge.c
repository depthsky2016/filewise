#include <llama/llama.h>
#include "llama_bridge.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

// 命名引擎（v0.7.4）：语法快路径 + 场景前缀复用。参考实现与逐字一致的测量见
// docs/research/prodcheck-20261003/parity/ 与 docs/2026-10-03-v0.7.4-方案.md「包 1」。
//
// KV 布局（kv_unified，一个 n_ctx 大小的共享缓冲）：
//   序列 0        = 工作序列，每次调用先清空、再拼出整段提示词的 KV；
//   序列 1..SLOTS = 前缀槽，各存一份「到『内容片段：\n』为止」的 KV（system + 指令不变，片段才变）。
// 槽以 token 序列为键（最长公共前缀），不信文本长度：BPE 在边界处可能合并，token 不等就自然少复用几个。

#define LB_SLOTS      4
#define LB_MIN_PREFIX 8                       // 短于此不值得占槽
#define LB_PREFIX_MARK "内容片段：\n"           // 提示词里「不变部分」与「片段」的分界

typedef struct { llama_token *tok; int n; unsigned long long used; } LBSlot;

struct LBContext {
    struct llama_model       *model;
    struct llama_context     *ctx;
    const struct llama_vocab *vocab;
    int                       n_vocab;
    llama_token_data         *cand;           // 慢路径用：全词表候选缓冲
    LBSlot                    slot[LB_SLOTS];
    unsigned long long        tick;
    int                       last_reused;
    int                       last_truncated;   // 上一次生成不是以 EOG 正常结束（撞 max_tokens / 输出缓冲写满 / 无合法候选 / 解码失败）
};

static bool g_backend = false;

LBContext *lb_load(const char *gguf_path, int n_ctx, int n_gpu_layers) {
    if (!g_backend) { llama_backend_init(); g_backend = true; }
    struct llama_model_params mp = llama_model_default_params();
    mp.n_gpu_layers = n_gpu_layers;
    struct llama_model *model = llama_model_load_from_file(gguf_path, mp);
    if (!model) return NULL;
    struct llama_context_params cp = llama_context_default_params();
    cp.n_ctx   = (uint32_t)n_ctx;
    cp.n_batch = (uint32_t)n_ctx;     // prompt fits in one batch
    cp.n_seq_max  = 1 + LB_SLOTS;     // 0 = 工作序列，1..LB_SLOTS = 前缀槽
    cp.kv_unified = true;             // 多序列共用一个 n_ctx 的缓冲（否则每个序列只分到 n_ctx/5）
    struct llama_context *ctx = llama_init_from_model(model, cp);
    if (!ctx) { llama_model_free(model); return NULL; }
    LBContext *c = (LBContext *)calloc(1, sizeof(LBContext));
    if (c) {
        c->model = model; c->ctx = ctx; c->vocab = llama_model_get_vocab(model);
        c->n_vocab = llama_vocab_n_tokens(c->vocab);
        c->cand = (llama_token_data *)malloc(sizeof(llama_token_data) * (size_t)c->n_vocab);
    }
    if (!c || !c->cand) { free(c); llama_free(ctx); llama_model_free(model); return NULL; }
    return c;
}

void lb_free(LBContext *c) {
    if (!c) return;
    for (int i = 0; i < LB_SLOTS; i++) free(c->slot[i].tok);
    free(c->cand);
    if (c->ctx)   llama_free(c->ctx);
    if (c->model) llama_model_free(c->model);
    free(c);
}

int lb_last_reused(const LBContext *c) { return c ? c->last_reused : 0; }
int lb_last_truncated(const LBContext *c) { return c ? c->last_truncated : 0; }

static int lcp(const llama_token *a, int na, const llama_token *b, int nb) {
    int n = na < nb ? na : nb, i = 0;
    while (i < n && a[i] == b[i]) i++;
    return i;
}

static int tokenize(const struct llama_vocab *vocab, const char *s, int len, llama_token **out) {
    int n = -llama_tokenize(vocab, s, len, NULL, 0, true, true);
    if (n <= 0) return -1;
    llama_token *t = (llama_token *)malloc(sizeof(llama_token) * (size_t)n);
    if (!t) return -1;
    if (llama_tokenize(vocab, s, len, t, n, true, true) < 0) { free(t); return -1; }
    *out = t;
    return n;
}

// 提示词里「到分界为止」的前缀有多少个 token。拿前缀文本单独分词，再与整段分词求公共前缀：
// 边界处 BPE 合并导致不一致时，取一致的那一段，槽里存的永远是整段分词的真实前缀。
static int prefix_len(const struct llama_vocab *vocab, const char *prompt, const llama_token *toks, int n) {
    const char *mk = strstr(prompt, LB_PREFIX_MARK);
    if (!mk) return 0;
    int plen = (int)(mk - prompt) + (int)strlen(LB_PREFIX_MARK);
    llama_token *pt = NULL;
    int np = tokenize(vocab, prompt, plen, &pt);
    if (np <= 0) return 0;
    int l = lcp(pt, np, toks, n);
    free(pt);
    return l;
}

static void slots_reset(LBContext *c) {
    for (int i = 0; i < LB_SLOTS; i++) { free(c->slot[i].tok); c->slot[i].tok = NULL; c->slot[i].n = 0; c->slot[i].used = 0; }
    llama_memory_clear(llama_get_memory(c->ctx), true);
}

// 把工作序列 0 里 [0, plen) 的 KV 存进一个槽（零额外计算，只是给这些 cell 再挂一个序列号）。
// 优先顶替「被新前缀完整包含」的旧槽，其次空槽，最后 LRU。
static void slot_store(LBContext *c, const llama_token *toks, int plen) {
    int v = -1;
    for (int i = 0; i < LB_SLOTS && v < 0; i++)
        if (c->slot[i].n > 0 && c->slot[i].n <= plen && lcp(c->slot[i].tok, c->slot[i].n, toks, plen) == c->slot[i].n) v = i;
    for (int i = 0; i < LB_SLOTS && v < 0; i++) if (c->slot[i].n == 0) v = i;
    if (v < 0) { v = 0; for (int i = 1; i < LB_SLOTS; i++) if (c->slot[i].used < c->slot[v].used) v = i; }
    llama_token *copy = (llama_token *)malloc(sizeof(llama_token) * (size_t)plen);
    if (!copy) return;
    memcpy(copy, toks, sizeof(llama_token) * (size_t)plen);
    llama_memory_t mem = llama_get_memory(c->ctx);
    llama_memory_seq_rm(mem, 1 + v, -1, -1);
    llama_memory_seq_cp(mem, 0, 1 + v, 0, plen);
    free(c->slot[v].tok);
    c->slot[v].tok = copy; c->slot[v].n = plen; c->slot[v].used = ++c->tick;
}

// 贪心取一个 token，语法约束与 llama_sampler_greedy(grammar) 逐字等价但快得多：
// 先取无语法的 argmax（并列取最小 id，与 greedy 一致），只把这一个候选交给语法检查；
// 通过就直接用，被拒才对全词表做语法掩码再贪心。无论哪条路径，选定后都必须 accept 推进语法状态。
// 返回 -1 = 没有任何合法候选。
static llama_token pick(LBContext *c, struct llama_sampler *gr) {
    const float *lg = llama_get_logits_ith(c->ctx, -1);
    if (!lg) return -1;
    int nv = c->n_vocab, best = 0;
    float bl = lg[0];
    for (int j = 1; j < nv; j++) if (lg[j] > bl) { bl = lg[j]; best = j; }
    if (!gr) return best;
    llama_token_data td = { best, bl, 0.0f };
    llama_token_data_array one = { &td, 1, -1, false };
    llama_sampler_apply(gr, &one);
    llama_token id = best;
    if (td.logit == -INFINITY) {
        llama_token_data *all = c->cand;
        for (int j = 0; j < nv; j++) { all[j].id = j; all[j].logit = lg[j]; all[j].p = 0.0f; }
        llama_token_data_array arr = { all, (size_t)nv, -1, false };
        llama_sampler_apply(gr, &arr);
        id = -1;
        float b2 = -INFINITY;
        for (int j = 0; j < nv; j++) if (all[j].logit > b2) { b2 = all[j].logit; id = all[j].id; }
    }
    if (id >= 0) llama_sampler_accept(gr, id);
    return id;
}

int lb_generate(LBContext *c, const char *prompt, const char *gbnf, int max_tokens, char *out, int out_cap) {
    if (!c || !c->ctx || out_cap < 1) return -1;
    out[0] = 0;
    c->last_reused = 0;
    c->last_truncated = 0;
    const struct llama_vocab *vocab = c->vocab;
    llama_memory_t mem = llama_get_memory(c->ctx);

    llama_token *toks = NULL;
    int n = tokenize(vocab, prompt, (int)strlen(prompt), &toks);
    if (n <= 0) return -1;
    if (n + max_tokens > (int)llama_n_ctx(c->ctx)) { free(toks); return -1; }

    // 与各槽求最长公共前缀；至少留 1 个 token 现算（要拿它的 logits）
    int best = -1, best_l = 0;
    for (int i = 0; i < LB_SLOTS; i++) {
        if (c->slot[i].n <= 0) continue;
        int l = lcp(toks, n, c->slot[i].tok, c->slot[i].n);
        if (l > best_l) { best_l = l; best = i; }
    }
    int reuse = best_l < n - 1 ? best_l : n - 1;

    llama_memory_seq_rm(mem, 0, -1, -1);
    if (best >= 0 && reuse > 0) {
        llama_memory_seq_cp(mem, 1 + best, 0, 0, reuse);
        c->slot[best].used = ++c->tick;
    } else {
        reuse = 0;
    }
    int rc = llama_decode(c->ctx, llama_batch_get_one(toks + reuse, n - reuse));
    if (rc != 0) {
        // 多半是 KV 缓冲被槽占满：清掉全部槽，整段重算一次
        slots_reset(c);
        reuse = 0;
        best_l = 0;        // 槽已清空：下面「前缀没被任何槽覆盖」的判断要据此把本次前缀重新存进槽（否则这一轮白白少复用一次）
        rc = llama_decode(c->ctx, llama_batch_get_one(toks, n));
        if (rc != 0) { free(toks); return -1; }
    }
    c->last_reused = reuse;

    // 前缀没被任何槽完整覆盖 → 把这次的前缀存进一个槽（懒预置）
    int plen = prefix_len(vocab, prompt, toks, n);
    if (plen >= LB_MIN_PREFIX && plen > best_l && plen < n) slot_store(c, toks, plen);
    free(toks);

    struct llama_sampler *gr = llama_sampler_init_grammar(vocab, gbnf, "root");

    int written = 0, ended = 0;      // ended = 以 EOG 正常结束；其余出口都算被截断（撞 max_tokens、缓冲写满、无合法候选、解码失败）
    char piece[512];
    for (int i = 0; i < max_tokens; i++) {
        llama_token id = pick(c, gr);   // 取 token 并推进语法
        if (id < 0) break;
        if (llama_vocab_is_eog(vocab, id)) { ended = 1; break; }
        int np = llama_token_to_piece(vocab, id, piece, (int)sizeof(piece), 0, false);
        if (np > 0) {
            if (written + np >= out_cap) break;
            memcpy(out + written, piece, np);
            written += np;
        }
        llama_token one = id;
        struct llama_batch nb = llama_batch_get_one(&one, 1);
        if (llama_decode(c->ctx, nb) != 0) break;
    }
    out[written] = 0;
    c->last_truncated = !ended;      // 截断时可能停在半个 UTF-8 字符 / 半个词上，调用方应当作无效结果丢弃
    if (gr) llama_sampler_free(gr);
    return written;
}
