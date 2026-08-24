// WebLLM wrapper: the model is downloaded once into the browser's cache and
// then runs on-device through WebGPU. Nothing is sent anywhere.

import * as webllm from "https://esm.run/@mlc-ai/web-llm";

// Any id from `availableModels()` works; the picker stores the choice in
// localStorage. Browser builds are small, so 2B is the sweet spot on phones.
export const DEFAULT_MODEL = "Qwen3.5-2B-q4f16_1-MLC";

/**
 * Phones have far less GPU memory to give a web page than a laptop does, and
 * a model that does not fit does not degrade — it fails to load at all. The
 * same family one size down fits comfortably: 1.6 GB instead of 2.2.
 */
export const SMALL_MODEL = "Qwen3.5-0.8B-q4f16_1-MLC";

export function looksLikePhone() {
  if (typeof navigator === "undefined") return false;
  const memory = navigator.deviceMemory ?? 8;
  const touch = matchMedia?.("(pointer: coarse)")?.matches ?? false;
  return memory <= 4 || (touch && Math.min(screen.width, screen.height) < 500);
}

/** What to load when the visitor has expressed no preference. */
export function suggestedModel() {
  return looksLikePhone() ? SMALL_MODEL : DEFAULT_MODEL;
}
export const FALLBACK_CONTEXT = 4096;

function records() {
  return webllm.prebuiltAppConfig?.model_list ?? [];
}

export function availableModels() {
  return records().map((model) => model.model_id);
}

/** Prebuilt models declare their own window; overflowing it is a hard error. */
export function contextWindow(modelId) {
  const record = records().find((model) => model.model_id === modelId);
  return record?.overrides?.context_window_size
    ?? record?.context_window_size
    ?? FALLBACK_CONTEXT;
}

export function approximateSizeMB(modelId) {
  return Math.round(records().find((m) => m.model_id === modelId)?.vram_required_MB ?? 0);
}

/** The configured model when this WebLLM build has it, else the closest small one. */
export function resolveModel(preferred = DEFAULT_MODEL) {
  const models = availableModels();
  if (!models.length || models.includes(preferred)) return preferred;
  const preferences = [
    /^Qwen3\.5-2B.*q4f16/i,
    /^Qwen3\.5-(0\.8B|4B).*q4f16/i,
    /^Qwen3-(1\.7B|4B).*q4f16/i,
    /^Qwen.*q4f16/i,
    /q4f16/i,
  ];
  for (const pattern of preferences) {
    const found = models.find((id) => pattern.test(id));
    if (found) return found;
  }
  return models[0];
}

/** True when the weights are already in the browser's cache — no download. */
export async function isCached(modelId) {
  try {
    return await webllm.hasModelInCache(modelId);
  } catch {
    return false;
  }
}

export function isSupported() {
  return typeof navigator !== "undefined" && "gpu" in navigator;
}

/** WebGPU (and crypto.randomUUID) only exist in secure contexts. */
export function isSecure() {
  return typeof window === "undefined" || window.isSecureContext;
}

export class Brain {
  constructor() {
    this.engine = null;
    this.modelId = null;
  }

  get ready() {
    return this.engine !== null;
  }

  get contextWindow() {
    return this.modelId ? contextWindow(this.modelId) : FALLBACK_CONTEXT;
  }

  async load(modelId, onProgress) {
    if (!isSecure()) {
      throw new Error("Local models need a secure page (https:// or localhost). Over a plain http:// LAN address the browser hides WebGPU.");
    }
    if (!isSupported()) {
      throw new Error("This browser has no WebGPU. Use Chrome or Edge, or Safari on iOS 18+.");
    }
    await this.unload();
    this.engine = await webllm.CreateMLCEngine(modelId, {
      initProgressCallback: (report) => onProgress?.(report.text, report.progress ?? 0),
    });
    this.modelId = modelId;
  }

  async unload() {
    if (!this.engine) return;
    try { await this.engine.unload?.(); } catch { /* already gone */ }
    this.engine = null;
    this.modelId = null;
  }

  /**
   * Temperature defaults to 0: a rules judge asked the same question twice
   * should not answer differently, and sampling is where "inconsistent" comes
   * from. Prose passes (teaching) can raise it.
   */
  async chat(system, user, { temperature = 0, maxTokens = 600, onToken, schema } = {}) {
    if (!this.engine) throw new Error("No model loaded yet.");
    // Qwen3.x reasons before answering unless told not to. With a 4k window
    // and a few hundred output tokens, thinking would eat the answer.
    const prompt = /qwen3/i.test(this.modelId ?? "") ? `${user}\n\n/no_think` : user;
    const request = {
      messages: [
        { role: "system", content: system },
        { role: "user", content: prompt },
      ],
      temperature,
      max_tokens: maxTokens,
    };

    // A schema turns "please reply in JSON" into a decoding constraint, which
    // is the difference between a small model that usually complies and one
    // that cannot do otherwise.
    if (schema) {
      const reply = await this.engine.chat.completions.create({
        ...request,
        response_format: { type: "json_object", schema: JSON.stringify(schema) },
      });
      return reply.choices?.[0]?.message?.content ?? "";
    }

    const stream = await this.engine.chat.completions.create({ ...request, stream: true });
    let text = "";
    for await (const chunk of stream) {
      const piece = chunk.choices?.[0]?.delta?.content ?? "";
      if (piece) { text += piece; onToken?.(text); }
    }
    return text;
  }
}
