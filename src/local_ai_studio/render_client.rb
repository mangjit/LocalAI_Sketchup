# frozen_string_literal: true

require 'json'
require 'base64'
require 'uri'

module LocalAIStudio
  module RenderClient
    @active_request = nil
    @poll_timer = nil

    def self.cancel
      if @poll_timer
        UI.stop_timer(@poll_timer)
        @poll_timer = nil
      end
      if @active_request
        begin
          @active_request.cancel
        rescue StandardError
          nil
        end
        @active_request = nil
      end
    end

    def self.generate(settings, params, &callback)
      cancel
      backend = (params['backend'] || settings['render_backend'] || 'a1111').to_s
      case backend
      when 'a1111'
        generate_a1111(settings, params, &callback)
      when 'comfyui'
        generate_comfyui(settings, params, &callback)
      when 'openai'
        generate_openai(settings, params, &callback)
      else
        callback.call({ ok: false, error: "Unknown render backend: #{backend}" })
      end
    end

    def self.generate_a1111(settings, params, &callback)
      base = Settings.normalize_base_url(params['render_url'] || settings['render_url'])
      url = "#{base}/sdapi/v1/img2img"

      respect = [[params['respect'].to_f, 0.05].max, 0.95].min
      denoising = (1.0 - respect).round(2)

      payload = {
        init_images: [params['image_base64'].to_s],
        prompt: params['prompt'].to_s,
        negative_prompt: params['negative_prompt'].to_s,
        denoising_strength: denoising,
        steps: [params['steps'].to_i, 1].max,
        cfg_scale: params['cfg'].to_f,
        width: params['width'].to_i,
        height: params['height'].to_i,
        resize_mode: 0
      }

      req = Sketchup::Http::Request.new(url, Sketchup::Http::POST)
      headers = { 'Content-Type' => 'application/json' }
      api_key = (params['render_api_key'] || settings['render_api_key']).to_s.strip
      headers['Authorization'] = "Bearer #{api_key}" unless api_key.empty?
      req.headers = headers
      req.body = JSON.generate(payload)
      @active_request = req

      req.start do |_r, res|
        @active_request = nil if @active_request == req
        code = res.status_code.to_i
        if code >= 200 && code < 300
          begin
            parsed = JSON.parse(res.body.to_s)
            img = (parsed['images'] || []).first
            if img
              callback.call({ ok: true, image_base64: img })
            else
              callback.call({ ok: false, error: 'A1111 returned no images.' })
            end
          rescue StandardError => e
            callback.call({ ok: false, error: "A1111 JSON parse error: #{e.message}" })
          end
        else
          msg = code == 0 ? "Cannot reach A1111/Forge at #{url}. Start it with --api." : "A1111 HTTP #{code}: #{res.body.to_s[0, 300]}"
          callback.call({ ok: false, error: msg })
        end
      end
    end

    def self.generate_comfyui(settings, params, &callback)
      base = Settings.normalize_base_url(params['render_url'] || settings['render_url'])
      upload_url = "#{base}/upload/image"
      raw_png = Base64.decode64(params['image_base64'].to_s)
      filename = "sketchup_vp_#{Time.now.to_i}.png"

      boundary = "----LocalAIStudio#{rand(1_000_000_000)}"
      body = build_multipart(
        boundary,
        fields: { 'overwrite' => 'true' },
        files: [{ name: 'image', filename: filename, content_type: 'image/png', data: raw_png }]
      )

      req = Sketchup::Http::Request.new(upload_url, Sketchup::Http::POST)
      req.headers = { 'Content-Type' => "multipart/form-data; boundary=#{boundary}" }
      req.body = body
      @active_request = req

      req.start do |_r, res|
        @active_request = nil if @active_request == req
        code = res.status_code.to_i
        if code < 200 || code >= 300
          msg = code == 0 ? "Cannot reach ComfyUI at #{base}." : "ComfyUI upload HTTP #{code}: #{res.body.to_s[0, 300]}"
          callback.call({ ok: false, error: msg })
          next
        end

        uploaded_name = begin
          JSON.parse(res.body.to_s)['name'] || filename
        rescue StandardError
          filename
        end

        respect = [[params['respect'].to_f, 0.05].max, 0.95].min
        denoise = (1.0 - respect).round(2)
        seed = rand(1..2_147_483_647)

        wf_str = (params['comfy_workflow'] || settings['comfy_workflow'] || Settings::DEFAULT_COMFY_WORKFLOW).to_s
        begin
          wf_obj = JSON.parse(wf_str)
          wf_obj = substitute_placeholders(wf_obj, {
            '{{IMAGE}}' => uploaded_name,
            '{{PROMPT}}' => params['prompt'].to_s,
            '{{NEGATIVE_PROMPT}}' => params['negative_prompt'].to_s,
            '{{DENOISE}}' => denoise,
            '{{STEPS}}' => [params['steps'].to_i, 1].max,
            '{{CFG}}' => params['cfg'].to_f,
            '{{SEED}}' => seed
          })
        rescue StandardError => e
          callback.call({ ok: false, error: "Invalid ComfyUI workflow JSON: #{e.message}" })
          next
        end

        prompt_url = "#{base}/prompt"
        req2 = Sketchup::Http::Request.new(prompt_url, Sketchup::Http::POST)
        req2.headers = { 'Content-Type' => 'application/json' }
        req2.body = JSON.generate({ prompt: wf_obj, client_id: 'sketchup_local_ai' })
        @active_request = req2

        req2.start do |_r2, res2|
          @active_request = nil if @active_request == req2
          if res2.status_code.to_i < 200 || res2.status_code.to_i >= 300
            callback.call({ ok: false, error: "ComfyUI /prompt HTTP #{res2.status_code}: #{res2.body.to_s[0, 300]}" })
            next
          end

          prompt_id = begin
            JSON.parse(res2.body.to_s)['prompt_id']
          rescue StandardError
            nil
          end
          unless prompt_id
            callback.call({ ok: false, error: 'ComfyUI did not return a prompt_id.' })
            next
          end

          poll_comfy_history(base, prompt_id, 0, &callback)
        end
      end
    end

    def self.poll_comfy_history(base, prompt_id, attempts, &callback)
      if attempts > 120
        callback.call({ ok: false, error: 'Timed out waiting for ComfyUI render.' })
        return
      end

      @poll_timer = UI.start_timer(1.5, false) do
        @poll_timer = nil
        url = "#{base}/history/#{prompt_id}"
        req = Sketchup::Http::Request.new(url, Sketchup::Http::GET)
        @active_request = req
        req.start do |_r, res|
          @active_request = nil if @active_request == req
          if res.status_code.to_i >= 200 && res.status_code.to_i < 300
            parsed = JSON.parse(res.body.to_s) rescue {}
            job = parsed[prompt_id]
            if job && job['outputs'].is_a?(Hash)
              img_info = nil
              job['outputs'].each_value do |node_out|
                next unless node_out.is_a?(Hash) && node_out['images'].is_a?(Array) && !node_out['images'].empty?
                img_info = node_out['images'].first
                break
              end
              if img_info
                fetch_comfy_image(base, img_info, &callback)
              else
                callback.call({ ok: false, error: 'ComfyUI finished but produced no images.' })
              end
            else
              poll_comfy_history(base, prompt_id, attempts + 1, &callback)
            end
          else
            poll_comfy_history(base, prompt_id, attempts + 1, &callback)
          end
        end
      end
    end

    def self.fetch_comfy_image(base, img_info, &callback)
      fname = URI.encode_www_form_component(img_info['filename'].to_s)
      sub = URI.encode_www_form_component(img_info['subfolder'].to_s)
      type = URI.encode_www_form_component((img_info['type'] || 'output').to_s)
      url = "#{base}/view?filename=#{fname}&subfolder=#{sub}&type=#{type}"

      req = Sketchup::Http::Request.new(url, Sketchup::Http::GET)
      @active_request = req
      req.start do |_r, res|
        @active_request = nil if @active_request == req
        if res.status_code.to_i >= 200 && res.status_code.to_i < 300
          b64 = Base64.strict_encode64(res.body.b)
          callback.call({ ok: true, image_base64: b64 })
        else
          callback.call({ ok: false, error: "ComfyUI /view HTTP #{res.status_code}" })
        end
      end
    end

    def self.generate_openai(settings, params, &callback)
      base = Settings.normalize_base_url(params['render_url'] || settings['render_url'])
      base = 'https://api.openai.com/v1' if base.empty?
      url = "#{base}/images/edits"
      raw_png = Base64.decode64(params['image_base64'].to_s)
      api_key = (params['render_api_key'] || settings['render_api_key'] || settings['api_key']).to_s.strip
      model = (params['render_model'] || settings['render_model'] || 'gpt-image-1').to_s.strip

      boundary = "----LocalAIStudioOAI#{rand(1_000_000_000)}"
      body = build_multipart(
        boundary,
        fields: {
          'model' => model,
          'prompt' => params['prompt'].to_s,
          'n' => '1',
          'size' => '1024x1024'
        },
        files: [{ name: 'image', filename: 'viewport.png', content_type: 'image/png', data: raw_png }]
      )

      req = Sketchup::Http::Request.new(url, Sketchup::Http::POST)
      headers = { 'Content-Type' => "multipart/form-data; boundary=#{boundary}" }
      headers['Authorization'] = "Bearer #{api_key}" unless api_key.empty?
      req.headers = headers
      req.body = body
      @active_request = req

      req.start do |_r, res|
        @active_request = nil if @active_request == req
        code = res.status_code.to_i
        if code >= 200 && code < 300
          begin
            parsed = JSON.parse(res.body.to_s)
            first = (parsed['data'] || []).first || {}
            if first['b64_json']
              callback.call({ ok: true, image_base64: first['b64_json'] })
            elsif first['url']
              download_url_to_base64(first['url'], &callback)
            else
              callback.call({ ok: false, error: 'Image API returned no image data.' })
            end
          rescue StandardError => e
            callback.call({ ok: false, error: "JSON parse error: #{e.message}" })
          end
        else
          callback.call({ ok: false, error: "Images API HTTP #{code}: #{res.body.to_s[0, 300]}" })
        end
      end
    end

    def self.download_url_to_base64(img_url, &callback)
      req = Sketchup::Http::Request.new(img_url, Sketchup::Http::GET)
      @active_request = req
      req.start do |_r, res|
        @active_request = nil if @active_request == req
        if res.status_code.to_i >= 200 && res.status_code.to_i < 300
          callback.call({ ok: true, image_base64: Base64.strict_encode64(res.body.b) })
        else
          callback.call({ ok: false, error: "Failed downloading generated image (HTTP #{res.status_code})" })
        end
      end
    end

    def self.build_multipart(boundary, fields: {}, files: [])
      crlf = "\r\n"
      buf = +''.b
      fields.each do |k, v|
        buf << "--#{boundary}#{crlf}".b
        buf << "Content-Disposition: form-data; name=\"#{k}\"#{crlf}#{crlf}".b
        buf << "#{v}#{crlf}".b
      end
      files.each do |f|
        buf << "--#{boundary}#{crlf}".b
        buf << "Content-Disposition: form-data; name=\"#{f[:name]}\"; filename=\"#{f[:filename]}\"#{crlf}".b
        buf << "Content-Type: #{f[:content_type]}#{crlf}#{crlf}".b
        buf << f[:data].b
        buf << crlf.b
      end
      buf << "--#{boundary}--#{crlf}".b
      buf
    end

    def self.substitute_placeholders(obj, map)
      case obj
      when Hash
        obj.transform_values { |v| substitute_placeholders(v, map) }
      when Array
        obj.map { |v| substitute_placeholders(v, map) }
      when String
        map.key?(obj) ? map[obj] : obj
      else
        obj
      end
    end
  end
end
