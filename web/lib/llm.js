// WebLLM wrapper: the model is downloaded once into the browser's cache and
// then runs on-device through WebGPU. Nothing is sent anywhere.

import * as webllm from "https://esm.run/@mlc-ai/web-llm";

// Swap this for any id in `availableModels()`; the picker in the UI writes
// the choice to localStorage.
export const DEFAULT_MODEL = "Qwen3.5-2B-Instruct-q4f16_1-MLC";

export function availableModels() {
  return (webllm.prebuiltAppConfig?.model_list ?? []).map((model) => model.model_id);
}

/** The configured model when it exists, otherwise the closest small Qwen. */
export function resolveModel(preferred = DEFAULT_MODEL) {
  const models = availableModels();
  if (!models.length) return preferred;
  if (models.includes(preferred)) return preferred;
  const fallbacks = [
    (id) => /^Qwen3\.5-2B/i.test(id),
    (id) => /^Qwen3.*(1\.7B|2B|3B|4B)/i.test(id),
    (id) => /Qwen.*Instruct/i.test(id),
    (id) => /(1\.5B|1\.7B|2B|3B)/i.test(id),
  ];
  for (const match of fallbacks) {
    const found = models.find((id) => match(id) && /q4f16|q4f32/i.test(id));
    if (found) return found;
  }
  return models[0];
}

export function isSupported() {
  return typeof navigator !== "undefined" && "gpu" in navigator;
}

export class Brain {
  constructor() {
    this.engine = null;
    this.modelId = null;
  }

  get ready() {
    return this.engine !== null;
  }

  async load(modelId, onProgress) {
    if (!isSupported()) {
      throw new Error("This browser has no WebGPU. Use Chrome/Edge, or Safari 18+ on iOS 18+.");
    }
    this.engine = await webllm.CreateMLCEngine(modelId, {
      initProgressCallback: (report) => onProgress?.(report.text, report.progress ?? 0),
    });
    this.modelId = modelId;
  }

  async unload() {
    await this.engine?.unload?.();
    this.engine = null;
  }

  async chat(system, user, { temperature = 0.2, maxTokens = 1600, onToken } = {}) {
    if (!this.engine) throw new Error("No model loaded yet.");
    const stream = await this.engine.chat.completions.create({
      messages: [
        { role: "system", content: system },
        { role: "user", content: user },
      ],
      temperature,
      max_tokens: maxTokens,
      stream: true,
    });
    let text = "";
    for await (const chunk of stream) {
      const piece = chunk.choices?.[0]?.delta?.content ?? "";
      if (piece) { text += piece; onToken?.(text); }
    }
    return text;
  }
}
