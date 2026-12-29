# frozen_string_literal: true

require 'json'
require 'fileutils'

module LocalAIStudio
  module Settings
    SETTINGS_FILE = File.join(__dir__, 'settings.json').freeze

    DEFAULT_SYSTEM_PROMPT = <<~PROMPT.strip
      You are Local AI Studio 2, an expert SketchUp 2027 architect, Ruby API engineer, and 3D modeling assistant running directly inside SketchUp.

      Core Rules:
      - SketchUp internal units are INCHES. Convert metric/imperial units cleanly (`1.m`, `30.cm`, `100.mm`, `10.feet`).
      - Prefer the structured tools (`find_entities`, `inspect_entity`, `check_overlaps`, `delete_entities`, `transform_entities`, `paint_entities`, `manage_scenes`, `select_and_zoom`, `create_extension`, `trigger_ai_render`, `export_to_layout`, `run_ruby`) instead of writing exploratory Ruby scripts.
      - Never call `model.start_operation` or `commit_operation` inside `run_ruby` — the host wraps every execution in a single undoable operation with automatic rollback on errors.
      - Group newly created geometry cleanly (`ents.add_group`), give clear names, and print brief summaries with `puts`.
      - When the user references entities like `@[GroupName #12345]` or `@Tag:Name`, inspect the resolved context carefully before making edits.
    PROMPT

    # Always injected by main.rb regardless of custom/legacy system_prompt in settings.json
    CORE_RUNTIME_RULES = <<~RULES.strip
      MANDATORY SKETCHUP API & SPATIAL SAFETY RULES:
      1. SketchUp Ruby API Pitfalls (NEVER make these mistakes):
         - Tags are `model.layers` and `entity.layer` / `entity.layer = layer`. NEVER call `model.tags`, `entity.tag`, or `entity.tag=` (they do NOT exist in SketchUp Ruby!).
         - `Geom::BoundingBox#height` is Y and `#depth` is Z! NEVER use `bb.height` or `bb.depth` — ALWAYS use `bb.min` / `bb.max` (`[x, y, z]`, Z = vertical). Note: `min_xyz`/`max_xyz`/`size_xyz` are JSON keys returned by tools, NOT Ruby methods on `Geom::BoundingBox`!
         - Horizontal faces on XY planes often face DOWN (`face.normal.z < 0`). ALWAYS run `face.reverse! if face.normal.z < 0` BEFORE `face.pushpull(+height)` so boxes extrude UP (`+Z`), never DOWN (`-Z`)!
         - Inside `run_ruby`, NEVER call `exit` (use `return` or `raise`), and NEVER call `ents.add_group(existing_group1, existing_group2)` (it invalidates Ruby references with `TypeError: reference to deleted Group` and strips group names!). ALWAYS create the parent container first (`pkg = parent_ents.add_group; pkg.name = ...`) and create each named sub-group directly inside `pkg.entities.add_group`.
         - A `def helper` method CANNOT see outer local variables like `model` — use lambdas (`make_mat = ->(name, hex) { ... }`) or pass `model`.
         - Use `model.find_entity_by_id(ID)` to directly access any top-level OR nested group/component by ID. Note: if you delete all children of a group, SketchUp automatically deletes the empty parent group (check `auto_removed_empty_parents` returned by `delete_entities`) — simply create a fresh container group inside its grandparent!
      2. Inspect Before Editing & Respect Nested Hierarchy:
         - Use `find_entities` and `inspect_entity` BEFORE modifying or deleting anything. Room furniture is often nested inside a parent group (e.g. `AI_Interior_Design_Package > GF_Powder_Vanity_Pkg`), while a top-level group with the room's name/tag (e.g. `Powder_Vanity`) is often the ROOM WALLS!
         - NEVER delete groups flagged `likely_architectural: true` (walls, slabs, floors, ceilings, doors, windows, or full-height raw-geometry room shells). The host strictly blocks structural deletion unless the user explicitly asks to remove walls/structure.
      3. Accurate World Placement & Zero-Overlap Verification:
         - NEVER assume a nested group's local origin `[0, 0, 0]` is the room corner! Check `local_origin_xyz` and `coord_hint` from `inspect_entity`, and place geometry at the exact world `[X, Y, Z]` coordinates resting cleanly on the actual floor elevation (`max_z` of floor slab / `min_z` of room walls — NEVER assume `Z = 0`!).
         - Stay strictly inside the clear interior face of surrounding walls/stairs (check existing furniture bounds for exact wall faces) and keep door swing clearances open.
         - After creating or moving furniture, review `created_entities` bounds and `overlap_warnings` (severe collisions are auto-rolled back) and fix any issues before finishing.
      4. Architectural Furniture Detail & Domain Accuracy (NEVER Build Plain Placeholder Cubes!):
         - In bathroom / powder room contexts, "closet" / "WC" means a **water closet (toilet)** unless the user explicitly says "linen closet" or "wardrobe".
         - NEVER represent furniture, sanitary fixtures, or lighting as single plain 6-face rectangular boxes! Build realistic, multi-part, properly proportioned architectural 3D geometry with cohesive materials (warm wood/fluted millwork, stone/marble countertop, glossy ceramic sanitaryware, brushed brass/matte black metal hardware, mirror glass, warm emissive LED/globe lighting):
           * **Vanity:** Floating or plinth cabinet + recessed/fluted drawer/door panels + pulls + stone countertop + sculpted vessel or undermount sink basin (with inner recess & drain) + multi-part curved faucet (base, neck, spout, lever) + framed/arched backlit mirror.
           * **Water Closet (WC / Toilet):** Sculpted rounded bowl/pedestal with inner cavity, seat & lid ring, rear cistern or concealed wall flush plate with dual-flush buttons — properly oriented facing into the room with front knee clearance.
           * **Lighting:** Wall sconces or pendant/LED fixtures with mounting backplate, metallic arm/housing, and glass diffuser/glowing LED strip.
         - Give every sub-group a clear descriptive name (never leave `Group#...`).
    RULES

    MODE_PROMPTS = {
      'auto' => 'Mode: AUTO AGENT. Automatically inspect the model, choose the best structured tool or Ruby script, verify zero overlaps, and execute the user request cleanly.',
      'help' => 'Mode: HELP CENTER. Answer SketchUp 2027 workflow, tool, shortcut, LayOut, and troubleshooting questions clearly and concisely. Do NOT modify model geometry unless explicitly asked.',
      'ruby' => 'Mode: RUBY & EXTENSION BUILDER. Write clean SketchUp Ruby 3.4 code or build full reusable SketchUp extensions using the `create_extension` tool. Always explain what the code does.',
      '3d'   => 'Mode: 3D OBJECT GENERATOR. Build rich, well-proportioned, multi-part 3D SketchUp components with realistic materials and grouped sub-components. When updating an existing room, ALWAYS inspect the room walls, floor Z elevation, doors, and existing nested furniture first, never delete walls, and verify zero overlaps.'
    }.freeze

    DEFAULT_COMFY_WORKFLOW = JSON.pretty_generate({
      '3' => {
        'class_type' => 'KSampler',
        'inputs' => {
          'seed' => '{{SEED}}',
          'steps' => '{{STEPS}}',
          'cfg' => '{{CFG}}',
          'sampler_name' => 'euler',
          'scheduler' => 'normal',
          'denoise' => '{{DENOISE}}',
          'model' => ['4', 0],
          'positive' => ['6', 0],
          'negative' => ['7', 0],
          'latent_image' => ['12', 0]
        }
      },
      '4' => {
        'class_type' => 'CheckpointLoaderSimple',
        'inputs' => { 'ckpt_name' => 'sd_xl_base_1.0.safetensors' }
      },
      '6' => {
        'class_type' => 'CLIPTextEncode',
        'inputs' => { 'text' => '{{PROMPT}}', 'clip' => ['4', 1] }
      },
      '7' => {
        'class_type' => 'CLIPTextEncode',
        'inputs' => { 'text' => '{{NEGATIVE_PROMPT}}', 'clip' => ['4', 1] }
      },
      '8' => {
        'class_type' => 'VAEDecode',
        'inputs' => { 'samples' => ['3', 0], 'vae' => ['4', 2] }
      },
      '9' => {
        'class_type' => 'SaveImage',
        'inputs' => { 'filename_prefix' => 'SketchUp_LocalAI', 'images' => ['8', 0] }
      },
      '10' => {
        'class_type' => 'LoadImage',
        'inputs' => { 'image' => '{{IMAGE}}' }
      },
      '12' => {
        'class_type' => 'VAEEncode',
        'inputs' => { 'pixels' => ['10', 0], 'vae' => ['4', 2] }
      }
    }).freeze

    DEFAULTS = {
      'provider' => 'ollama',
      'base_url' => 'http://localhost:11434/v1',
      'api_key' => '',
      'model' => 'qwen2.5-coder:7b',
      'agent_mode' => 'auto',
      'temperature' => 0.2,
      'max_tokens' => 16384,
      'max_agent_steps' => 20,
      'use_tools' => true,
      'auto_run_ruby' => false,
      'send_model_context' => true,
      'system_prompt' => DEFAULT_SYSTEM_PROMPT,
      'render_backend' => 'a1111',
      'render_url' => 'http://127.0.0.1:7860',
      'render_api_key' => '',
      'render_model' => 'gpt-image-1',
      'render_width' => 1024,
      'render_height' => 768,
      'render_respect' => 0.55,
      'render_steps' => 24,
      'render_cfg' => 7.0,
      'comfy_workflow' => DEFAULT_COMFY_WORKFLOW
    }.freeze

    def self.load
      data = DEFAULTS.dup
      if File.exist?(SETTINGS_FILE)
        parsed = JSON.parse(File.read(SETTINGS_FILE, encoding: 'UTF-8'))
        if parsed.is_a?(Hash)
          data.merge!(parsed)
          # Auto-upgrade legacy v1 default system prompt so users get v2.1 tool guidance
          sp = data['system_prompt'].to_s
          if sp.start_with?('You are Local AI Studio, an expert SketchUp 2027 Ruby API architect') &&
             sp.include?('`get_model_context`, `run_ruby`, `capture_viewport`')
            data['system_prompt'] = DEFAULT_SYSTEM_PROMPT
          end
          # Reasoning models (o3/claude-thinking/qwen3) exhaust 4096 max_tokens during thinking
          data['max_tokens'] = 16384 if data['max_tokens'].to_i == 4096
        end
      end
      data
    rescue StandardError => e
      warn("[LocalAIStudio] Failed to load settings: #{e.message}")
      DEFAULTS.dup
    end

    def self.save(new_settings)
      merged = load.merge(new_settings.transform_keys(&:to_s))
      FileUtils.mkdir_p(File.dirname(SETTINGS_FILE))
      File.write(SETTINGS_FILE, JSON.pretty_generate(merged), encoding: 'UTF-8')
      merged
    end

    def self.normalize_base_url(url)
      url.to_s.strip.sub(%r{/+\z}, '')
    end
  end
end
