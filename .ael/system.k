import ael
import ael.impl
import ael.ref

# Étude architecture for the languages AEL parses (TypeScript/JavaScript, C, Python).
# The Swift app and packages are outside AEL's language set; see architecture.waiver in
# formal/specify.json. Their boundaries are enforced by SwiftPM targets and the ast-grep rules in lint/.

ael.Decision("byos_layering") {
    title = "BYOS core stays below its provider adapters and the sidecar"
    statement = "@byos/core holds shared OAuth, vault and pacing logic and must not import a provider adapter or the Étude sidecar host."
    rationale = "The adapters and the sidecar build on core; a reverse import would create a cycle and pull provider or app code into every consumer of core."
    rejected_alternatives = {
        single_package = "One package would let any provider reach another provider's tokens."
    }
    governs = [ref.component("byos_core")]
}

ael.Decision("adapters_independent_of_host") {
    title = "Provider adapters never reach into the Étude sidecar"
    statement = "Vendored BYOS adapters are app-agnostic: they must not import the Étude sidecar host or its protocol server."
    rationale = "BYOS is vendored from its own repository and shared with other apps; Étude-specific code lives only in mac/Sidecar/src."
    rejected_alternatives = {
        app_hooks_in_adapters = "Calling Étude code from an adapter would break every other BYOS consumer."
    }
    governs = [
        ref.component("byos_providers"),
        ref.component("byos_chatgpt_local"),
        ref.component("byos_claude_local"),
        ref.component("byos_grok_local"),
    ]
}

ael.Decision("tools_stay_offline") {
    title = "Training and asset tools never ship in the app"
    statement = "Python training and asset tools and the repository scripts are development-time code and are not imported by the sidecar."
    rationale = "The sidecar bundle must contain only the protocol server and the BYOS adapters."
    rejected_alternatives = {
        shared_helpers = "Sharing helpers between tools and the sidecar would bundle build-time code into the app."
    }
    governs = [ref.component("sidecar_host")]
}

ael.Component("sidecar_host") {
    title = "Étude LLM sidecar host"
    statement = "Speak newline-delimited JSON over stdio with the Swift app and route requests to the BYOS adapters; only this component writes to stdout."
    forbids = [
        ael.Forbid(ref.component("repo_scripts")) { per = [ref.decision("tools_stay_offline")] },
    ]
}

ael.Component("byos_core") {
    title = "BYOS core"
    statement = "Shared OAuth flows, credential vault, request pacing and model catalogue for the provider adapters."
    forbids = [
        ael.Forbid(ref.component("sidecar_host")) { per = [ref.decision("byos_layering")] },
        ael.Forbid(ref.component("byos_providers")) { per = [ref.decision("byos_layering")] },
        ael.Forbid(ref.component("byos_chatgpt_local")) { per = [ref.decision("byos_layering")] },
        ael.Forbid(ref.component("byos_claude_local")) { per = [ref.decision("byos_layering")] },
        ael.Forbid(ref.component("byos_grok_local")) { per = [ref.decision("byos_layering")] },
    ]
}

ael.Component("byos_providers") {
    title = "BYOS key-based providers"
    statement = "Adapters for API-key providers (Claude API, OpenRouter, Groq, Hugging Face, Grok key)."
    forbids = [ael.Forbid(ref.component("sidecar_host")) { per = [ref.decision("adapters_independent_of_host")] }]
}

ael.Component("byos_chatgpt_local") {
    title = "BYOS ChatGPT sign-in adapter"
    statement = "Sign in with a ChatGPT plan and stream completions."
    forbids = [ael.Forbid(ref.component("sidecar_host")) { per = [ref.decision("adapters_independent_of_host")] }]
}

ael.Component("byos_claude_local") {
    title = "BYOS Claude subscription adapter"
    statement = "Sign in with a Claude Pro/Max subscription (loopback or paste code) and stream completions."
    forbids = [ael.Forbid(ref.component("sidecar_host")) { per = [ref.decision("adapters_independent_of_host")] }]
}

ael.Component("byos_grok_local") {
    title = "BYOS SuperGrok device-code adapter"
    statement = "Sign in with SuperGrok through the device-code flow and stream completions."
    forbids = [ael.Forbid(ref.component("sidecar_host")) { per = [ref.decision("adapters_independent_of_host")] }]
}

ael.Component("kokoro_shim") {
    title = "sherpa-onnx C shim"
    statement = "C API surface of sherpa-onnx used by the Kokoro voice (header is upstream sherpa-onnx)."
}

ael.Component("training_tools") {
    title = "Board model training and asset tools"
    statement = "Python Modal training for PieceNet and the asset generator; development-time only."
}

ael.Component("repo_scripts") {
    title = "Repository and lint scripts"
    statement = "BYOS re-vendoring, lint configuration and lint rule fixtures; development-time only."
}

ael.Component("web_legacy") {
    title = "Legacy browser version"
    statement = "Earlier browser version of Étude with the upstream Stockfish WASM build."
}

impl.Bind(ref.component("sidecar_host")) { owns = [impl.glob("mac/Sidecar/src/**"), impl.glob("mac/Sidecar/build.mjs")] }
impl.Bind(ref.component("byos_core")) { owns = [impl.glob("mac/Sidecar/byos/byos-core/src/**")] }
impl.Bind(ref.component("byos_providers")) { owns = [impl.glob("mac/Sidecar/byos/byos-providers/src/**")] }
impl.Bind(ref.component("byos_chatgpt_local")) { owns = [impl.glob("mac/Sidecar/byos/byos-chatgpt-local/src/**")] }
impl.Bind(ref.component("byos_claude_local")) { owns = [impl.glob("mac/Sidecar/byos/byos-claude-local/src/**")] }
impl.Bind(ref.component("byos_grok_local")) { owns = [impl.glob("mac/Sidecar/byos/byos-grok-local/src/**")] }
impl.Bind(ref.component("kokoro_shim")) { owns = [impl.glob("mac/Packages/KokoroTTS/Sources/CSherpaOnnx/**")] }
impl.Bind(ref.component("training_tools")) { owns = [impl.glob("mac/Tools/TrainBoardModel/modal/**"), impl.glob("mac/scripts/gen-assets.py")] }
impl.Bind(ref.component("repo_scripts")) { owns = [impl.glob("scripts/**"), impl.glob("lint/**"), impl.glob("tests/**"), impl.glob("eslint.config.mjs")] }
impl.Bind(ref.component("web_legacy")) { owns = [impl.glob("web/**")] }
