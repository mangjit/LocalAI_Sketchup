# LocalAI_Sketchup (Local AI Studio 2)

An open-source alternative to **SketchUp AI Assistant** and **SketchUp AI Render** — connect **Custom OpenAI APIs** and **Local Models** (**Ollama**, **LM Studio**, **OpenRouter**, **vLLM**, **Automatic1111/Forge**, **ComfyUI**) natively inside SketchUp with zero subscription credits and zero telemetry.

## Download & Install (1-Minute Setup)

1. Download **`LocalAIStudio_v2.1.0.rbz`** from the [**Latest Release**](https://github.com/mangjit/LocalAI_Sketchup/releases/latest).
2. Open **SketchUp** (2024–2027).
3. Go to **Extensions → Extension Manager → Install Extension…** and select `LocalAIStudio_v2.1.0.rbz`.
4. Launch from **Extensions → Local AI Studio 2** or the **Local AI Studio 2** toolbar icon.

## Key Features

### 1. Multi-Mode AI Assistant (OpenAI-Compatible)
- **4 Specialized Modes:**
  - **Auto** — Automatically inspects your active model and calls SketchUp tools or Ruby scripts.
  - **Help** — SketchUp workflow, tools, LayOut, and troubleshooting Q&A without altering geometry.
  - **Ruby** — Write, test, and run Ruby 3.4 code or scaffold complete reusable SketchUp extensions.
  - **3D** — Generate structured, multi-part, grouped 3D components with clean dimensions and materials.
- **15 Native SketchUp Agent Tools** (with automatic fallback for local models that don't support OpenAI tool calling, configurable 20-step budget, and one-click **Undo Turn**):
  - `get_model_context` — Active model units, entity counts, top-level groups/components (up to 180) + nested interior package previews with unambiguous world `[X, Y, Z]` `min_xyz`/`max_xyz`/`size_xyz`, selection, tags, materials, scenes, and camera.
  - `find_entities` — Recursively search top-level and nested groups/components by name/path query, tag (layer), type, or 3D bounding box region.
  - `inspect_entity` — Deeply inspect any top-level or nested entity's world bounds, child furniture groups, `likely_architectural` status, and nearby entities in the same room.
  - `check_overlaps` — Detect real furniture-to-furniture overlaps and wall/floor face clipping (ignoring flush contact and hollow room enclosures).
  - `delete_entities` — Safely delete top-level or nested groups/components with built-in architectural/wall deletion protection.
  - `transform_entities` — Move, rotate, scale, or array-copy top-level or nested objects in one undoable operation with automatic overlap warnings.
  - `paint_entities` — Apply existing model materials or create new `#RRGGBB` color materials.
  - `select_and_zoom` — Select top-level or nested entities by ID and zoom the camera straight to them.
  - `manage_scenes` — List, create, switch, update, delete scenes and set standard views (`top`, `front`, `right`, `left`, `back`, `iso`, `zoom_extents`).
  - `run_ruby` — Undo-safe SketchUp Ruby execution (`start_operation` / `commit_operation` with automatic `abort_operation` rollback on errors, **architectural wall/slab delete protection**, and **automatic post-run overlap warnings**).
  - `create_extension` — Scaffold, save, and live-load reusable custom SketchUp extensions directly into `Plugins/`.
  - `trigger_ai_render` — Launch AI Render directly from a chat prompt.
  - `export_to_layout` — Export model scenes to a multi-page `.layout` document using SketchUp's native `Layout::Document` API.
  - `capture_viewport` & `undo_last_action`.
- **Compact Dropdown Prompt Library & Smart `@Tag` / `@Entity` Pre-Resolution:**
  - Categorized **Prompt Presets** dropdown (`Modeling & 3D`, `Edit & Organize`, `Help & Workflows`, `Ruby & Custom Extensions`, `Scenes, Render & LayOut`).
  - Live **`@ Insert Entity`** dropdown listing your active model's top-level and nested groups, components, tags, and scenes; `@Tag:...` and `@[Name #ID]` mentions are automatically resolved (including nearby room furniture & floor Z) on Step 0, and clicking any `@Entity` chip selects & zooms to it in SketchUp.
  - Optional **Viewport** vision attachment for vision-capable models (`gpt-4o`, `qwen2.5vl`, `gemma3`, `llava`, etc.).

### 2. Local / Custom AI Render Tab
- Captures the active SketchUp viewport and renders via:
  - **Automatic1111 / SD Forge WebUI** (`http://127.0.0.1:7860`, launched with `--api`)
  - **ComfyUI** (`http://127.0.0.1:8188`, with an editable API workflow JSON template)
  - **OpenAI-Compatible Images API** (`/v1/images/edits`, e.g. `gpt-image-1`)
- **10 Architectural & Interior Style Presets** in a compact dropdown (*Photorealistic Exterior*, *Modern Warm Interior*, *Golden Hour / Dusk*, *Night Architectural Lighting*, *Scandinavian Minimalist*, *Luxury Wood & Marble*, *Architectural Watercolor*, *Pencil & Marker Sketch*, *White Clay Maquette*, *Aerial Drone Site*).
- One-click **Save PNG** and **Add as Scene** (imports the generated render aligned to your active camera on a dedicated scene & tag).

### 3. Privacy & Zero-CORS Architecture
- All HTTP requests use SketchUp's native `Sketchup::Http::Request` (no browser CORS headaches with `localhost`).
- Settings are stored locally in `settings.json` inside your SketchUp `Plugins/local_ai_studio/` folder and never sent anywhere except the LLM/render endpoint you configure.
- 100% self-contained offline HTML/CSS/JS UI with zero external CDN dependencies.

## Quick Configuration

Open the **Settings** tab inside **Local AI Studio 2**:

| Provider | Base URL | API Key |
|---|---|---|
| **Ollama (Local)** | `http://localhost:11434/v1` | *(leave blank)* |
| **LM Studio (Local)** | `http://localhost:1234/v1` | *(leave blank)* |
| **OpenAI** | `https://api.openai.com/v1` | Your `sk-...` key |
| **OpenRouter** | `https://openrouter.ai/api/v1` | Your OpenRouter key |
| **Custom OpenAI** | `http://localhost:8000/v1` | Optional |

Click **Fetch Models**, pick your model, and click **Save Settings**.

## Building the `.rbz` from Source

On Windows PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File .\build_rbz.ps1
```

This creates a cross-platform (forward-slash ZIP) `dist\LocalAIStudio_v2.1.0.rbz` and `dist\SHA256SUMS.txt`.

## License

MIT License — see [LICENSE.txt](LICENSE.txt).
