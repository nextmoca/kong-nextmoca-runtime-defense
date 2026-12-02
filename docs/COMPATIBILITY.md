# Compatibility

## Release-Tested Contract

| Dimension | Supported | Notes |
|---|---|---|
| Gateway runtime | Kong Gateway 3.8 | Tested in the official container image. |
| Configuration mode | DB-less declarative configuration | The supplied Helm values use `database: off`. |
| CPU architectures | Linux `amd64` and `arm64` | The release workflow publishes a multi-architecture OCI manifest. |
| OpenAI | Chat Completions and Responses requests, including tool-call loops | `request_adapter: auto` resolves unambiguous bodies. |
| Anthropic | Messages requests, including `tool_use` and `tool_result` loops | Use `request_adapter: anthropic_messages` for ambiguous simple message arrays. |
| Gemini | Native GenerateContent requests, including function calling | Native provider shape, not an OpenAI compatibility shim. |
| Delivery modes | `shadow`, `active`, `quarantine`, `enforce` | Start with `shadow`; validate security modes with the live smoke test. |

## Request Boundary

The plugin screens text that is already present in a provider-bound request.
It does not independently fetch RAG documents, inspect tool execution, govern
provider responses, or reach into an agent's memory store. The application
must route the next LLM request through Kong after it has assembled tool
output, retrieval results, memory, or conversation history.

## Screened Request Content

The task is the text of the latest user turn that contains user-authored text.
The conversation fields listed below are sent to Next Moca as candidate
records wherever they appear, including tool results that follow the latest
user turn. System and developer instructions (`system` and `developer` messages, Responses `instructions`, Anthropic `system`, Gemini `systemInstruction`) and every tool and parameter description are sent whole as `instruction` records. They are never trimmed or replaced with the omission marker. When the hosted service quarantines a planted instruction inside one (on an operating point with instruction screening, in `quarantine` or `enforce` mode), the returned text is written into the same field; otherwise the field is unchanged.

| Adapter | Sent as candidate records | Not sent as candidate records |
|---|---|---|
| `openai_chat` | `user`, `assistant`, `tool`, and legacy `function` message content, as a string or as each `text` part of a content array | `system` and `developer` messages, `tool_calls`, `function_call`, null or absent content, and non-text parts such as `image_url`, `input_audio`, and `file` |
| `openai_responses` | `user` and `assistant` message content, as a string or as each `input_text` or `output_text` part; `function_call_output` and `custom_tool_call_output` output, as a string or as each `input_text` part | `instructions`, `system` and `developer` messages, `function_call`, `custom_tool_call`, `reasoning`, and non-text parts such as `input_image` and `input_file` |
| `anthropic_messages` | String message content, `text` blocks, and `tool_result` content, as a string or as each `text` block | Top-level `system`, `tool_use`, `thinking`, `redacted_thinking`, `image`, `document`, server tool use and server tool result blocks (such as web search and code execution results), and non-text blocks inside `tool_result` |
| `gemini_generate_content` | `text` parts, `functionResponse.response`, and `codeExecutionResult.output` | `systemInstruction`, thought parts, `functionCall`, `executableCode`, `inlineData`, and `fileData` |

A Gemini `functionResponse` record is the response's `output` string when
that is its only field, and otherwise the whole `response` object as JSON. A replacement for a whole `response` object is written back as that
object when it is JSON, and otherwise as `{"output": "<replacement>"}`.

The plugin writes each delivered excerpt into the field the record came from
and leaves the rest of the body unchanged. A candidate record that the hosted
service does not select is replaced with an omission marker. Keep text that
must always reach the model in system or developer instructions, which are
never trimmed, not in conversation turns or tool results.

These requests are reported as unsupported and are passed through or blocked
according to `unsupported_shape`, never partially transformed:

- a request with no user turn that contains text;
- a message or part that is not a JSON object, or a message without a role;
- an OpenAI message role other than `system`, `developer`, `user`,
  `assistant`, `tool`, or `function` (Chat Completions) or `system`,
  `developer`, `user`, or `assistant` (Responses);
- message, part, or tool output content that is neither a string, null, nor
  an array;
- an Anthropic message with a role other than `user` or `assistant`, or a
  Gemini content entry without a `user`, `model`, or `function` role;
- a Gemini `functionResponse` whose `response` is missing or not an object,
  or a Gemini part that combines `text`, `functionResponse`, or
  `codeExecutionResult`;
- an OpenAI Responses input item type not listed above.

## Not Yet A Compatibility Claim

The initial release does not claim validation for Kong versions other than
3.8, Konnect-managed deployments, hybrid control-plane/data-plane topology,
traditional database-backed configuration, streaming provider bodies, or
non-Linux runtime environments. Those can be added only with a corresponding
integration test and release-matrix entry.
