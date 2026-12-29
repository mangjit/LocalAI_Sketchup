# frozen_string_literal: true

require 'json'

module LocalAIStudio
  module LLMClient
    @active_request = nil

    OPENAI_TOOLS = [
      {
        type: 'function',
        function: {
          name: 'get_model_context',
          description: 'Inspect the active SketchUp model: units, top-level groups/components (up to 180) AND nested room/interior package children with exact world [X,Y,Z] min_xyz/max_xyz/size_xyz in inches, likely_architectural flags, selection, tags, materials, scenes, and camera.',
          parameters: { type: 'object', properties: {}, required: [] }
        }
      },
      {
        type: 'function',
        function: {
          name: 'find_entities',
          description: 'Recursively search top-level AND nested groups/components by name/path query, tag (layer) name, type, or 3D world bounding box region. Use this FIRST to find rooms, walls, and nested furniture packages instead of writing exploratory Ruby scripts.',
          parameters: {
            type: 'object',
            properties: {
              query: { type: 'string', description: 'Case-insensitive space-separated keywords matched against entity name, parent path, and tag.' },
              tag: { type: 'string', description: 'Filter by SketchUp Tag (layer) name substring.' },
              type: { type: 'string', enum: %w[Group ComponentInstance], description: 'Optional entity type filter.' },
              region_min_xyz: { type: 'array', items: { type: 'number' }, description: '[min_x, min_y, min_z] in inches to search within a 3D box.' },
              region_max_xyz: { type: 'array', items: { type: 'number' }, description: '[max_x, max_y, max_z] in inches to search within a 3D box.' },
              include_nested: { type: 'boolean', description: 'Search inside nested groups/components (default true).' },
              max_depth: { type: 'integer', description: 'Max nesting depth 1..6 (default 4).' },
              limit: { type: 'integer', description: 'Max matches to return (default 50).' }
            },
            required: []
          }
        }
      },
      {
        type: 'function',
        function: {
          name: 'inspect_entity',
          description: 'Deeply inspect any top-level or nested group/component by entity_id: exact world min_xyz/max_xyz/size_xyz, likely_architectural warning, direct child groups/components, AND nearby/overlapping entities (such as nested furniture inside a room, floor slab Z, and doors).',
          parameters: {
            type: 'object',
            properties: {
              entity_id: { type: 'integer', description: 'Target entityID.' },
              include_nearby: { type: 'boolean', description: 'Include nearby/overlapping visible entities (default true).' },
              margin_inches: { type: 'number', description: 'Search margin around bounds in inches (default 6.0).' }
            },
            required: ['entity_id']
          }
        }
      },
      {
        type: 'function',
        function: {
          name: 'check_overlaps',
          description: 'Check whether specific entities (or a proposed 3D box) overlap any existing furniture or clip into wall/floor faces in the model. Always call after placing/moving furniture to guarantee zero collisions.',
          parameters: {
            type: 'object',
            properties: {
              entity_ids: { type: 'array', items: { type: 'integer' }, description: 'Entity IDs to check for overlaps (omit to use selection).' },
              box_min_xyz: { type: 'array', items: { type: 'number' }, description: 'Optional proposed placement [min_x, min_y, min_z] in inches.' },
              box_max_xyz: { type: 'array', items: { type: 'number' }, description: 'Optional proposed placement [max_x, max_y, max_z] in inches.' },
              tolerance_inches: { type: 'number', description: 'Ignore flush contact <= tolerance (default 0.5 inches).' },
              ignore_ids: { type: 'array', items: { type: 'integer' }, description: 'Optional entity IDs to ignore.' }
            },
            required: []
          }
        }
      },
      {
        type: 'function',
        function: {
          name: 'delete_entities',
          description: 'Safely delete specific top-level or nested furniture/non-structural groups/components by entity_ids. Architectural walls, slabs, floors, doors, windows, and room shells are strictly protected by the host.',
          parameters: {
            type: 'object',
            properties: {
              entity_ids: { type: 'array', items: { type: 'integer' }, description: 'Entity IDs to delete.' }
            },
            required: ['entity_ids']
          }
        }
      },
      {
        type: 'function',
        function: {
          name: 'transform_entities',
          description: 'Move, rotate around Z, scale, or array-copy selected entities or specific top-level/nested entity IDs in one undoable step. Automatically checks for overlaps afterward.',
          parameters: {
            type: 'object',
            properties: {
              entity_ids: { type: 'array', items: { type: 'integer' }, description: 'Target entityIDs (top-level or nested); omit to use current selection.' },
              move_inches: { type: 'array', items: { type: 'number' }, description: '[dx, dy, dz] offset in inches.' },
              rotate_z_deg: { type: 'number', description: 'Rotation angle in degrees around Z axis.' },
              scale: { type: 'number', description: 'Uniform scale factor (e.g. 1.2).' },
              copy_count: { type: 'integer', description: 'If > 0, creates N arrayed copies using move_inches and rotate_z_deg step.' }
            },
            required: []
          }
        }
      },
      {
        type: 'function',
        function: {
          name: 'paint_entities',
          description: 'Paint selected entities or top-level/nested entity_ids with an existing material name or hex color (#RRGGBB).',
          parameters: {
            type: 'object',
            properties: {
              entity_ids: { type: 'array', items: { type: 'integer' } },
              material_or_hex: { type: 'string', description: 'Existing SketchUp material name or #RRGGBB hex color.' },
              new_material_name: { type: 'string', description: 'Optional name if creating a new color material.' }
            },
            required: ['material_or_hex']
          }
        }
      },
      {
        type: 'function',
        function: {
          name: 'select_and_zoom',
          description: 'Select specific top-level or nested entity IDs in SketchUp and zoom the viewport camera to them.',
          parameters: {
            type: 'object',
            properties: {
              entity_ids: { type: 'array', items: { type: 'integer' } }
            },
            required: ['entity_ids']
          }
        }
      },
      {
        type: 'function',
        function: {
          name: 'manage_scenes',
          description: 'List, create, switch, update, delete SketchUp scenes or switch to standard views (top, front, right, left, back, iso, zoom_extents).',
          parameters: {
            type: 'object',
            properties: {
              action: { type: 'string', enum: %w[list create switch update delete view] },
              name: { type: 'string', description: 'Scene name.' },
              standard_view: { type: 'string', enum: %w[top bottom front back left right iso zoom_extents] }
            },
            required: ['action']
          }
        }
      },
      {
        type: 'function',
        function: {
          name: 'run_ruby',
          description: 'Execute SketchUp Ruby 3.4 code inside the active model. Wrapped in one undoable operation with host-enforced architectural-wall delete protection AND automatic post-run overlap checking. IMPORTANT: use model.find_entity_by_id(ID) for nested groups, model.layers/entity.layer (NEVER tags/tag), face.reverse! if face.normal.z < 0 before pushpull(+h), never call exit, and transform world coordinates by parent_world_tr.inverse when adding geometry inside nested groups.',
          parameters: {
            type: 'object',
            properties: {
              code: { type: 'string', description: 'Valid SketchUp Ruby code.' },
              operation_name: { type: 'string', description: 'Short Undo label.' }
            },
            required: ['code']
          }
        }
      },
      {
        type: 'function',
        function: {
          name: 'create_extension',
          description: 'Scaffold, save, and live-load a reusable custom SketchUp Extension in the Plugins folder.',
          parameters: {
            type: 'object',
            properties: {
              extension_id: { type: 'string', description: 'Lowercase snake_case folder/file id (e.g. quick_stair_tool).' },
              display_name: { type: 'string', description: 'Human-readable extension name.' },
              description: { type: 'string', description: 'Short extension description.' },
              ruby_code: { type: 'string', description: 'Complete main.rb Ruby code defining menu/toolbar/commands.' }
            },
            required: %w[extension_id display_name ruby_code]
          }
        }
      },
      {
        type: 'function',
        function: {
          name: 'trigger_ai_render',
          description: 'Capture the active SketchUp viewport and launch AI Render using the configured local/OpenAI render backend.',
          parameters: {
            type: 'object',
            properties: {
              prompt: { type: 'string', description: 'Architectural/interior rendering prompt.' },
              negative_prompt: { type: 'string' },
              respect: { type: 'number', description: 'Respect model geometry 0.1..0.9 (default 0.55).' }
            },
            required: ['prompt']
          }
        }
      },
      {
        type: 'function',
        function: {
          name: 'export_to_layout',
          description: 'Export the active saved SketchUp model scenes into a multi-page .layout document.',
          parameters: {
            type: 'object',
            properties: {
              output_path: { type: 'string', description: 'Optional absolute output .layout path.' }
            },
            required: []
          }
        }
      },
      {
        type: 'function',
        function: {
          name: 'capture_viewport',
          description: 'Capture the current SketchUp viewport to PNG.',
          parameters: {
            type: 'object',
            properties: {
              width: { type: 'integer' },
              height: { type: 'integer' }
            },
            required: []
          }
        }
      },
      {
        type: 'function',
        function: {
          name: 'undo_last_action',
          description: 'Undo the last SketchUp modeling operation.',
          parameters: { type: 'object', properties: {}, required: [] }
        }
      }
    ].freeze

    @active_request = nil
    @timeout_timer = nil
    REQUEST_TIMEOUT_SEC = 180

    def self.stop_timeout
      return unless @timeout_timer

      UI.stop_timer(@timeout_timer)
      @timeout_timer = nil
    end

    def self.cancel
      stop_timeout
      return unless @active_request

      begin
        @active_request.cancel
      rescue StandardError
        nil
      end
      @active_request = nil
    end

    def self.build_headers(api_key)
      headers = { 'Content-Type' => 'application/json', 'Accept' => 'application/json' }
      key = api_key.to_s.strip
      headers['Authorization'] = "Bearer #{key}" unless key.empty?
      headers
    end

    def self.fetch_models(base_url, api_key, &callback)
      base = Settings.normalize_base_url(base_url)
      url = "#{base}/models"
      req = Sketchup::Http::Request.new(url, Sketchup::Http::GET)
      req.headers = build_headers(api_key)
      @active_request = req

      started = Time.now
      req.start do |_request, response|
        @active_request = nil if @active_request == req
        elapsed_ms = ((Time.now - started) * 1000).round
        code = response.status_code.to_i
        body = response.body.to_s

        if code >= 200 && code < 300
          begin
            parsed = JSON.parse(body)
            models = if parsed.is_a?(Hash) && parsed['data'].is_a?(Array)
                       parsed['data'].map { |m| m['id'] || m['name'] }.compact.uniq.sort
                     elsif parsed.is_a?(Hash) && parsed['models'].is_a?(Array)
                       parsed['models'].map { |m| m['name'] || m['model'] || m['id'] }.compact.uniq.sort
                     elsif parsed.is_a?(Array)
                       parsed.map { |m| m.is_a?(Hash) ? (m['id'] || m['name']) : m.to_s }.compact.uniq.sort
                     else
                       []
                     end
            callback.call({ ok: true, models: models, status: code, elapsed_ms: elapsed_ms })
          rescue StandardError => e
            callback.call({ ok: false, error: "Invalid JSON from #{url}: #{e.message}", status: code })
          end
        elsif base.include?(':11434') && !base.end_with?('/api')
          ollama_tags = base.sub(%r{/v1\z}, '') + '/api/tags'
          req2 = Sketchup::Http::Request.new(ollama_tags, Sketchup::Http::GET)
          req2.start do |_r2, res2|
            if res2.status_code.to_i >= 200 && res2.status_code.to_i < 300
              begin
                p2 = JSON.parse(res2.body.to_s)
                m2 = (p2['models'] || []).map { |m| m['name'] }.compact.uniq.sort
                callback.call({ ok: true, models: m2, status: res2.status_code.to_i, elapsed_ms: ((Time.now - started) * 1000).round })
              rescue StandardError => e
                callback.call({ ok: false, error: e.message })
              end
            else
              callback.call({ ok: false, error: "HTTP #{code} from #{url}: #{body[0, 300]}", status: code })
            end
          end
        else
          err_msg = code == 0 ? "Connection failed to #{url} (is the server running?)" : "HTTP #{code} from #{url}: #{body[0, 300]}"
          callback.call({ ok: false, error: err_msg, status: code })
        end
      end
    end

    def self.chat_completion(settings, messages, allow_tools: true, &callback)
      base = Settings.normalize_base_url(settings['base_url'])
      url = base.end_with?('/chat/completions') ? base : "#{base}/chat/completions"

      mode = settings['agent_mode'].to_s
      enable_tools = allow_tools && settings['use_tools'] && mode != 'help'

      payload = {
        model: settings['model'].to_s.strip,
        messages: messages,
        temperature: settings['temperature'].to_f,
        stream: false
      }
      max_t = settings['max_tokens'].to_i
      payload[:max_tokens] = max_t if max_t > 0
      if enable_tools
        payload[:tools] = OPENAI_TOOLS
        payload[:tool_choice] = 'auto'
      end

      req = Sketchup::Http::Request.new(url, Sketchup::Http::POST)
      req.headers = build_headers(settings['api_key'])
      req.body = JSON.generate(payload)
      @active_request = req
      finished = false

      stop_timeout
      @timeout_timer = UI.start_timer(REQUEST_TIMEOUT_SEC, false) do
        @timeout_timer = nil
        next if finished || @active_request != req

        finished = true
        begin
          req.cancel
        rescue StandardError
          nil
        end
        @active_request = nil
        callback.call({ ok: false, error: "Request timed out after #{REQUEST_TIMEOUT_SEC}s waiting for #{url}. Try clicking New to keep context concise, or check your LLM server." })
      end

      req.start do |_request, response|
        next if finished
        finished = true
        stop_timeout
        @active_request = nil if @active_request == req
        code = response.status_code.to_i
        body = response.body.to_s

        if code >= 200 && code < 300
          begin
            parsed = JSON.parse(body)
            choice = (parsed['choices'] || []).first
            unless choice && choice['message']
              callback.call({ ok: false, error: "Unexpected response format: #{body[0, 400]}" })
              next
            end
            callback.call({
              ok: true,
              message: choice['message'],
              finish_reason: choice['finish_reason'],
              usage: parsed['usage']
            })
          rescue StandardError => e
            callback.call({ ok: false, error: "JSON parse error: #{e.message}" })
          end
        elsif enable_tools && (code == 400 || code == 422) && body.downcase.include?('tool')
          chat_completion(settings, messages, allow_tools: false, &callback)
        else
          err_detail = begin
            parsed_err = JSON.parse(body)
            parsed_err.dig('error', 'message') || parsed_err['error'].to_s || body[0, 400]
          rescue StandardError
            body[0, 400]
          end
          msg = code == 0 ? "Could not reach #{url}. Check that your LLM server is running and the Base URL is correct." : "HTTP #{code}: #{err_detail}"
          callback.call({ ok: false, error: msg, status: code })
        end
      end
    end
  end
end
