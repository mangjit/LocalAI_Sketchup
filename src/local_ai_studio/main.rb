# frozen_string_literal: true

require 'json'
require_relative 'settings'
require_relative 'sketchup_tools'
require_relative 'llm_client'
require_relative 'render_client'

module LocalAIStudio
  MAX_AGENT_STEPS = 8

  class << self
    def show_dialog
      if @dialog && @dialog.visible?
        @dialog.bring_to_front
        return
      end

      @conversation ||= []
      @agent_running = false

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
      end

      dlg.add_action_callback('refresh_mentions') do |_ctx|
        send_to_ui('mentions_loaded', SketchUpTools.list_mentions)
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
        send_to_ui('chat_cleared', { ok: true })
      end

      dlg.add_action_callback('cancel_request') do |_ctx|
        LLMClient.cancel
        RenderClient.cancel
        @agent_running = false
        send_to_ui('request_cancelled', { ok: true })
      end

      dlg.add_action_callback('undo_last') do |_ctx|
        res = SketchUpTools.undo_last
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

    def run_agent_step(settings, step_idx)
      unless @agent_running
        send_to_ui('chat_done', {})
        return
      end

      if step_idx >= MAX_AGENT_STEPS
        @agent_running = false
        send_to_ui('chat_error', { error: "Stopped after #{MAX_AGENT_STEPS} agent tool steps." })
        return
      end

      mode = (settings['agent_mode'] || 'auto').to_s
      mode_hint = Settings::MODE_PROMPTS[mode] || Settings::MODE_PROMPTS['auto']
      sys_prompt = "#{settings['system_prompt']}\n\n#{mode_hint}"
      if settings['send_model_context'] && step_idx == 0 && mode != 'help'
        ctx = SketchUpTools.get_model_context
        sys_prompt = "#{sys_prompt}\n\nCurrent Active SketchUp Model Snapshot (JSON):\n#{JSON.generate(ctx)}"
      end

      api_messages = [{ 'role' => 'system', 'content' => sys_prompt }] + @conversation
      send_to_ui('chat_status', { text: step_idx == 0 ? "Thinking [#{mode.upcase}] (#{settings['model']})..." : "Agent step #{step_idx + 1}..." })

      LLMClient.chat_completion(settings, api_messages) do |res|
        next unless @agent_running

        unless res[:ok]
          @agent_running = false
          send_to_ui('chat_error', { error: res[:error] })
          next
        end

        msg = res[:message]
        tool_calls = msg['tool_calls']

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

    def execute_tool_call(name, args)
      case name
      when 'get_model_context'
        SketchUpTools.get_model_context
      when 'transform_entities'
        SketchUpTools.transform_entities(args)
      when 'paint_entities'
        SketchUpTools.paint_entities(args)
      when 'select_and_zoom'
        SketchUpTools.select_and_zoom(args['entity_ids'])
      when 'manage_scenes'
        SketchUpTools.manage_scenes(args)
      when 'run_ruby'
        SketchUpTools.run_ruby(args['code'].to_s, args['operation_name'] || 'Local AI Action')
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
        SketchUpTools.undo_last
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
