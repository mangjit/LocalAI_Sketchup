# frozen_string_literal: true

require 'json'
require_relative 'settings'
require_relative 'sketchup_tools'
require_relative 'llm_client'
require_relative 'render_client'

module LocalAIStudio
  DEFAULT_MAX_AGENT_STEPS = 20

  MUTATING_TOOLS = %w[
    transform_entities
    paint_entities
    delete_entities
    run_ruby
  ].freeze

  class << self
    def show_dialog
      if @dialog && @dialog.visible?
        @dialog.bring_to_front
        return
      end

      @conversation = []
      @agent_running = false
      @last_turn_ops = 0

      @dialog = UI::HtmlDialog.new(
        dialog_title: 'Local AI Studio 2',
        preferences_key: 'com.local_ai_studio2.dialog',
        scrollable: true,
        resizable: true,
        width: 480,
        height: 780,
        min_width: 360,
        min_height: 500,
        style: UI::HtmlDialog::STYLE_DIALOG
      )

      register_callbacks(@dialog)
      @dialog.set_file(File.join(__dir__, 'ui', 'index.html'))
      @dialog.center
      @dialog.show
    end

    def send_to_ui(event_name, payload)
      return unless @dialog && @dialog.visible?

      js = "window.LocalAI && window.LocalAI.onRubyEvent(#{JSON.generate(event_name.to_s)}, #{JSON.generate(payload)});"
      @dialog.execute_script(js)
    rescue StandardError => e
      warn("[LocalAIStudio] send_to_ui error: #{e.message}")
    end

    def register_callbacks(dlg)
      dlg.add_action_callback('ready') do |_ctx|
        send_to_ui('settings_loaded', Settings.load)
        send_to_ui('mentions_loaded', SketchUpTools.list_mentions)
        send_to_ui('turn_ops_updated', { count: @last_turn_ops.to_i })
      end

      dlg.add_action_callback('refresh_mentions') do |_ctx|
        send_to_ui('mentions_loaded', SketchUpTools.list_mentions)
      end

      dlg.add_action_callback('reset_default_prompt') do |_ctx|
        saved = Settings.save({ 'system_prompt' => Settings::DEFAULT_SYSTEM_PROMPT })
        send_to_ui('settings_saved', { ok: true, settings: saved })
      end

      dlg.add_action_callback('zoom_entity') do |_ctx, json_str|
        parsed = JSON.parse(json_str.to_s) rescue {}
        res = SketchUpTools.select_and_zoom([parsed['id']])
        send_to_ui('toast', res)
      end

      dlg.add_action_callback('snap_dialog') do |_ctx, side|
        next unless @dialog
        case side.to_s
        when 'left'
          @dialog.set_size(430, 820)
          @dialog.set_position(16, 70)
        when 'right'
          @dialog.set_size(430, 820)
          @dialog.set_position(1020, 70)
        when 'compact'
          @dialog.set_size(390, 680)
        end
      end

      dlg.add_action_callback('save_settings') do |_ctx, json_str|
        begin
          parsed = JSON.parse(json_str.to_s)
          saved = Settings.save(parsed)
          send_to_ui('settings_saved', { ok: true, settings: saved })
        rescue StandardError => e
          send_to_ui('settings_saved', { ok: false, error: e.message })
        end
      end

      dlg.add_action_callback('fetch_models') do |_ctx, json_str|
        parsed = JSON.parse(json_str.to_s) rescue {}
        LLMClient.fetch_models(parsed['base_url'], parsed['api_key']) do |res|
          send_to_ui('models_fetched', res)
        end
      end

      dlg.add_action_callback('clear_chat') do |_ctx|
        LLMClient.cancel
        @agent_running = false
        @conversation = []
        @last_turn_ops = 0
        send_to_ui('chat_cleared', { ok: true })
        send_to_ui('turn_ops_updated', { count: 0 })
      end

      dlg.add_action_callback('cancel_request') do |_ctx|
        LLMClient.cancel
        RenderClient.cancel
        @agent_running = false
        send_to_ui('request_cancelled', { ok: true })
      end

      dlg.add_action_callback('undo_last') do |_ctx|
        res = SketchUpTools.undo_last(1)
        @last_turn_ops = [@last_turn_ops.to_i - 1, 0].max if res[:ok]
        send_to_ui('turn_ops_updated', { count: @last_turn_ops })
        send_to_ui('toast', res)
      end

      dlg.add_action_callback('undo_turn') do |_ctx|
        steps = [@last_turn_ops.to_i, 1].max
        res = SketchUpTools.undo_last(steps)
        @last_turn_ops = 0 if res[:ok]
        send_to_ui('turn_ops_updated', { count: @last_turn_ops })
        send_to_ui('toast', res)
      end

      dlg.add_action_callback('run_ruby_snippet') do |_ctx, json_str|
        parsed = JSON.parse(json_str.to_s) rescue {}
        res = SketchUpTools.run_ruby(parsed['code'].to_s, 'Local AI Manual Run')
        send_to_ui('ruby_snippet_result', res.merge(block_id: parsed['block_id']))
      end

      dlg.add_action_callback('send_chat') do |_ctx, json_str|
        parsed = JSON.parse(json_str.to_s) rescue {}
        handle_user_chat(parsed)
      end

      dlg.add_action_callback('capture_viewport') do |_ctx, json_str|
        parsed = JSON.parse(json_str.to_s) rescue {}
        res = SketchUpTools.capture_viewport_png(parsed['width'] || 1024, parsed['height'] || 768)
        send_to_ui('viewport_captured', res)
      end

      dlg.add_action_callback('render_generate') do |_ctx, json_str|
        parsed = JSON.parse(json_str.to_s) rescue {}
        trigger_render_pipeline(parsed)
      end

      dlg.add_action_callback('save_render_png') do |_ctx, json_str|
        parsed = JSON.parse(json_str.to_s) rescue {}
        res = SketchUpTools.save_base64_png(parsed['image_base64'])
        send_to_ui('toast', res)
      end

      dlg.add_action_callback('add_render_scene') do |_ctx, json_str|
        parsed = JSON.parse(json_str.to_s) rescue {}
        res = SketchUpTools.add_render_as_scene(parsed['image_base64'], parsed['scene_name'])
        send_to_ui('toast', res)
      end
    end

    def trigger_render_pipeline(parsed)
      settings = Settings.load
      if parsed['image_base64'].to_s.empty?
        vp = SketchUpTools.capture_viewport_png(parsed['width'] || settings['render_width'], parsed['height'] || settings['render_height'])
        unless vp[:ok]
          send_to_ui('render_result', vp)
          return vp
        end
        parsed['image_base64'] = vp[:base64]
        send_to_ui('viewport_captured', vp)
      end

      RenderClient.generate(settings, parsed) do |res|
        send_to_ui('render_result', res)
      end
      { ok: true, message: 'AI Render job submitted.' }
    end

    def handle_user_chat(params)
      prompt = params['prompt'].to_s.strip
      return if prompt.empty?

      settings = Settings.load
      if params['agent_mode'] && !params['agent_mode'].to_s.empty?
        settings['agent_mode'] = params['agent_mode'].to_s
      end
      if settings['model'].to_s.strip.empty?
        send_to_ui('chat_error', { error: 'Please select or enter a Model name in Settings first.' })
        return
      end

      @conversation ||= []
      @agent_running = true
      @last_turn_ops = 0
      @current_user_prompt = prompt
      send_to_ui('turn_ops_updated', { count: 0 })

      user_content = prompt
      if params['attach_viewport']
        vp = SketchUpTools.capture_viewport_png(800, 600)
        if vp[:ok]
          user_content = [
            { 'type' => 'text', 'text' => prompt },
            { 'type' => 'image_url', 'image_url' => { 'url' => "data:image/png;base64,#{vp[:base64]}" } }
          ]
        end
      end

      @conversation << { 'role' => 'user', 'content' => user_content }
      run_agent_step(settings, 0)
    end

    def build_system_prompt(settings, step_idx)
      mode = (settings['agent_mode'] || 'auto').to_s
      mode_hint = Settings::MODE_PROMPTS[mode] || Settings::MODE_PROMPTS['auto']
      parts = [
        settings['system_prompt'].to_s.strip,
        Settings::CORE_RUNTIME_RULES,
        mode_hint
      ]

      if step_idx == 0 && mode != 'help'
        if settings['send_model_context']
          ctx = SketchUpTools.get_model_overview
          parts << "Active SketchUp Model Overview (JSON):\n#{JSON.generate(ctx)}"
        end

        mentions_ctx = SketchUpTools.resolve_prompt_mentions(@current_user_prompt)
        if mentions_ctx && !mentions_ctx.empty?
          parts << "Pre-Resolved @Mentions & Nearby Room Context (JSON):\n#{JSON.generate(mentions_ctx)}"
        end
      end

      parts.reject(&:empty?).join("\n\n")
    end

    def run_agent_step(settings, step_idx, retried_length: false)
      unless @agent_running
        send_to_ui('chat_done', {})
        return
      end

      max_steps = [[(settings['max_agent_steps'] || DEFAULT_MAX_AGENT_STEPS).to_i, 4].max, 40].min
      force_final = step_idx >= max_steps

      sys_prompt = build_system_prompt(settings, step_idx)
      if force_final
        sys_prompt = "#{sys_prompt}\n\nYou have reached the tool-step budget (#{max_steps} steps). Do NOT call any more tools. Provide a clear, concise summary of what you completed, any warnings/overlaps found, and what (if anything) remains."
      end

      api_messages = [{ 'role' => 'system', 'content' => sys_prompt }] + @conversation
      mode = (settings['agent_mode'] || 'auto').to_s
      status_msg = if force_final
                     "Summarizing after #{max_steps} tool steps..."
                   elsif step_idx == 0
                     "Thinking [#{mode.upcase}] (#{settings['model']})..."
                   else
                     "Agent step #{step_idx + 1} / #{max_steps}..."
                   end
      send_to_ui('chat_status', { text: status_msg })

      LLMClient.chat_completion(settings, api_messages, allow_tools: !force_final) do |res|
        next unless @agent_running

        unless res[:ok]
          @agent_running = false
          # Remove dangling failed user turn on step 0 so retries stay clean
          @conversation.pop if step_idx == 0 && @conversation.last && @conversation.last['role'] == 'user'
          send_to_ui('chat_error', { error: res[:error] })
          next
        end

        msg = res[:message]
        tool_calls = force_final ? nil : msg['tool_calls']

        if tool_calls.is_a?(Array) && !tool_calls.empty?
          @conversation << {
            'role' => 'assistant',
            'content' => msg['content'],
            'tool_calls' => tool_calls
          }

          unless msg['content'].to_s.strip.empty?
            send_to_ui('chat_assistant_message', { content: msg['content'].to_s, interim: true })
          end

          tool_calls.each do |tc|
            tc_id = tc['id'] || "call_#{rand(100_000)}"
            fn_name = tc.dig('function', 'name').to_s
            raw_args = tc.dig('function', 'arguments')
            args = if raw_args.is_a?(Hash)
                     raw_args
                   else
                     JSON.parse(raw_args.to_s.empty? ? '{}' : raw_args.to_s) rescue {}
                   end

            tool_result = execute_tool_call(fn_name, args)
            if tool_result.is_a?(Hash) && tool_result[:ok] && mutating_tool_call?(fn_name, args)
              @last_turn_ops = @last_turn_ops.to_i + 1
              send_to_ui('turn_ops_updated', { count: @last_turn_ops })
            end

            send_to_ui('chat_tool_event', { name: fn_name, args: args, result: tool_result })

            @conversation << {
              'role' => 'tool',
              'tool_call_id' => tc_id,
              'name' => fn_name,
              'content' => JSON.generate(tool_result)
            }
          end

          run_agent_step(settings, step_idx + 1)
        else
          content = msg['content'].to_s
          if content.strip.empty?
            finish_reason = res[:finish_reason].to_s
            usage = res[:usage] || {}
            reasoning_tok = usage.dig('completion_tokens_details', 'reasoning_tokens')
            if finish_reason == 'length' && !retried_length
              bumped = [[settings['max_tokens'].to_i * 2, 16_384].max, 32_768].min
              retry_settings = settings.merge('max_tokens' => bumped)
              send_to_ui('chat_status', { text: "Hit max_tokens during reasoning — retrying with #{bumped} tokens..." })
              run_agent_step(retry_settings, step_idx, retried_length: true)
              next
            end

            @agent_running = false
            detail = "finish_reason=#{finish_reason.empty? ? 'unknown' : finish_reason}"
            detail += ", reasoning_tokens=#{reasoning_tok}" if reasoning_tok
            detail += ", max_tokens=#{settings['max_tokens']}"
            send_to_ui('chat_error', {
              error: "Model returned an empty response (#{detail}). Reasoning models can spend all max_tokens thinking before outputting a tool call — try increasing Max Tokens in Settings (e.g. 16384 or 32768) or clicking Send again."
            })
            next
          end

          @conversation << { 'role' => 'assistant', 'content' => content }
          @agent_running = false
          send_to_ui('chat_assistant_message', {
            content: content,
            usage: res[:usage],
            auto_run_ruby: settings['auto_run_ruby']
          })
          send_to_ui('chat_done', {})
          send_to_ui('mentions_loaded', SketchUpTools.list_mentions)
        end
      end
    end

    def mutating_tool_call?(name, args)
      return true if MUTATING_TOOLS.include?(name)
      return true if name == 'manage_scenes' && %w[create update delete].include?(args['action'].to_s.downcase)
      false
    end

    def user_authorized_structural_delete?(prompt)
      p = prompt.to_s
      return false if p.empty?

      !!(p =~ /\b(delete|remove|erase|demolish|knock\s+down|tear\s+down)\b.{0,40}\b(wall|walls|slab|slabs|floor|ceiling|roof|stair|stairs|door|window|structure|structural|partition|shell)\b/i)
    end

    def execute_tool_call(name, args)
      allow_arch = user_authorized_structural_delete?(@current_user_prompt)
      case name
      when 'get_model_context'
        SketchUpTools.get_model_context
      when 'find_entities'
        SketchUpTools.find_entities(args)
      when 'inspect_entity'
        SketchUpTools.inspect_entity(args)
      when 'check_overlaps'
        SketchUpTools.check_overlaps(args)
      when 'delete_entities'
        SketchUpTools.delete_entities(args.merge('allow_structural_delete' => allow_arch))
      when 'transform_entities'
        SketchUpTools.transform_entities(args)
      when 'paint_entities'
        SketchUpTools.paint_entities(args)
      when 'select_and_zoom'
        SketchUpTools.select_and_zoom(args['entity_ids'])
      when 'manage_scenes'
        SketchUpTools.manage_scenes(args)
      when 'run_ruby'
        SketchUpTools.run_ruby(
          args['code'].to_s,
          args['operation_name'] || 'Local AI Action',
          allow_structural_delete: allow_arch
        )
      when 'create_extension'
        SketchUpTools.create_extension(args)
      when 'trigger_ai_render'
        send_to_ui('bridge_render_started', args)
        trigger_render_pipeline({
          'prompt' => args['prompt'].to_s,
          'negative_prompt' => args['negative_prompt'].to_s,
          'respect' => args['respect'] || 0.55
        })
      when 'export_to_layout'
        SketchUpTools.export_to_layout(args)
      when 'capture_viewport'
        vp = SketchUpTools.capture_viewport_png(args['width'] || 800, args['height'] || 600)
        vp[:ok] ? { ok: true, path: vp[:path], width: vp[:width], height: vp[:height] } : vp
      when 'undo_last_action'
        SketchUpTools.undo_last(1)
      else
        { ok: false, error: "Unknown tool: #{name}" }
      end
    end

    def setup_ui
      return if @ui_loaded

      @ui_loaded = true
      cmd = UI::Command.new('Local AI Studio 2') { show_dialog }
      cmd.tooltip = 'Local AI Studio 2 (Custom OpenAI / Local LLM & AI Render)'
      cmd.status_bar_text = 'Open Local AI Studio 2 Assistant & Render panel'

      icon_path = File.join(__dir__, 'icons', 'local_ai.svg')
      if File.exist?(icon_path)
        cmd.small_icon = icon_path
        cmd.large_icon = icon_path
      end

      menu = UI.menu('Extensions')
      menu.add_item(cmd)

      toolbar = UI::Toolbar.new('Local AI Studio 2')
      toolbar.add_item(cmd)
      toolbar.restore
    end
  end

  setup_ui
end
