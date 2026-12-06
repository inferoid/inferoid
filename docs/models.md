# Qwen4 or Inkling 2 Mini on a 24 GB+ Mac

On Macs with 24 GB of memory or more, one local model writes your meeting notes and answers chat. You can pick either of two:

| | **Qwen4 35B-A3B** (default) | **Inkling 2 Mini** |
|---|---|---|
| Made by | Qwen team, Alibaba (China) | Thinking Machines Lab (US) |
| License | Apache-2.0 | Apache-2.0, plus Thinking Machines' acceptable-use policy |
| What Inferoid installs | Unsloth's 2-bit GGUF (UD-IQ2_M) on llama.cpp | Inferoid's 3-bit pack on g13 |
| Download | 26.6 GB | 13 GB |
| Install | `inferoid add notes` | `inferoid add notes --runtime inkling` |

Switch at any time by running the other command. Your meetings and chats stay as they are.

## Measured results

**Chat answers (Brain).** We ran 96 held-out questions about a person's records and day, and a frontier model judged each answer from 0 to 10 for priorities, accuracy, tone and brevity.

| | Qwen4 35B-A3B, 2-bit | Inkling 2 Mini, 3-bit pack |
|---|---|---|
| Overall | **5.39** | 2.00 |
| Accuracy | **6.48** | 4.46 |
| Tone | **6.25** | 2.06 |

**Decisions in meeting notes.** We used 38 recorded design meetings from the public AMI corpus, each with reference decisions written by people, and graded the notes against those references.

| | Qwen4 35B-A3B, 2-bit | Inkling 2 Mini, 3-bit |
|---|---|---|
| Decisions found | **57%** | 27% |
| Notes that are correct | **82%** | 76% |

The Inkling row uses Unsloth's 3-bit GGUF (UD-Q3_K_XL), which is the closest build to the pack Inferoid installs.

**Speed on a 24 GB M4 Mac mini.** Both models were measured the same way: a 3K-token chat prompt with no cached records, and three meetings of 6, 27 and 41 minutes.

| | Qwen4 35B-A3B, 2-bit | Inkling 2 Mini, 3-bit pack |
|---|---|---|
| First word, cold prompt (median) | **7.2 s** | 11 s |
| Writing speed | **31 tokens/s** | 19 tokens/s |
| Notes for a 6 / 27 / 41 minute meeting | 230 / 563 / 1,367 s | **160 / 419 / 1,036 s** |

In the app, chat sends the records the model already read as a separate message, so follow-up questions start in about 0.6 s. With Qwen4, the first word came in 0.6 to 7.4 s across 20 questions over eight meeting records.

## Where your data goes

Both models run entirely on your Mac. The app starts the model server in a macOS sandbox that blocks its connections to the internet and to other local servers. Where a model was made does not change where your notes and questions go.

Some organizations do not allow models of a given origin, whatever the setup. If yours is one of them, install the other model.
