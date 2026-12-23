# kabylakex 131K model benchmark notes

Measured 2026-12-23 on kabylakex-nixos (RTX 2060, 6 GiB; 5751 MiB usable).
All rates below are measured API timings, not estimates. The matched runs used
temperature 0, top_p 1, stream false, and
`chat_template_kwargs.enable_thinking=false`.

## Configurations

- Qwen4: 131072-token context, UD-IQ2_XS, q4_0 K/V, 1536 MiB classlru
  expert cache, text-only.
- Dory2: Q4_K_M DMix checkpoint, FP16 K/V, fit target 256 MiB. It was tested
  at 8192, 131072, and 262144 tokens of context.

## Deep-prompt throughput

The same prompt text was used for every row: 150 repetitions of
"The quick brown fox jumps over the lazy dog while the satellite maps the
coastline. " followed by "Count from 1 to 256, one number per line. No other
text." The request allowed 256 completion tokens. Prompt token counts differ
slightly because the models use different tokenizers.

| Model and context | Prompt tokens | Prefill | Decode | Wall time |
| --- | ---: | ---: | ---: | ---: |
| Qwen4, 131072 | 2443 | 259.1 tok/s | 48.52 tok/s | 14.78 s |
| Dory2, 8192 | 2437 | 1089.6 tok/s | 49.58 tok/s | 7.42 s |
| Dory2, 131072 | 2437 | 803.2 tok/s | 12.42 tok/s | 23.61 s |
| Dory2, 262144 | 2437 | 63.14 tok/s | 2.80 tok/s | 129.64 s |

These are single measured runs, not a statistical benchmark. All Dory2 rows
used FP16 K/V; the 8K test used `--fit off`, while the 131K and 262K tests used
`--fit on` with a 256 MiB margin.

## Coding smoke tests

Both models passed these three tasks with thinking disabled:

- Python `is_prime(n)`, including values below 2.
- Fix the empty-list division by zero in `average(nums)`; both returned `0`
  for empty input in the matched run.
- Rust `reverse_words(s: &str) -> String`.

Dory2 with reasoning enabled and no thinking budget consumed the 1024-token
cap in reasoning during the 8K test and returned no final content. For coding
use, send `chat_template_kwargs.enable_thinking=false` or configure a thinking
budget.

## Operating notes

The RTX 2060 is a single-GPU lease. Use `gpu-mode llm` for Qwen4 and
`gpu-mode dory` for Dory2; do not run both model services simultaneously.
The Dory2 launcher is `/home/cjdell/models/dory2/start-dory2-q4.sh` and now
uses `-c 131072`.
