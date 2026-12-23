# frozen_string_literal: true

require 'json'
require 'base64'
require 'stringio'
require 'tmpdir'
require 'fileutils'

module LocalAIStudio
  module SketchUpTools
    def self.get_model_context
      model = Sketchup.active_model
      return { error: 'No active SketchUp model.' } unless model

      opts = model.options['UnitsOptions']
      length_unit_map = {
        0 => 'inches', 1 => 'feet', 2 => 'millimeters',
        3 => 'centimeters', 4 => 'meters', 5 => 'yards'
      }
      unit_name = opts ? (length_unit_map[opts['LengthUnit']] || opts['LengthUnit'].to_s) : 'unknown'

      ents = model.active_entities
      counts = Hash.new(0)
      top_objects = []

      ents.each do |e|
        type_name = e.typename
        counts[type_name] += 1
        next unless (e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)) && top_objects.length < 50

        bb = e.bounds
        name = entity_display_name(e)
        top_objects << {
          id: e.entityID,
          type: type_name,
          name: name,
          tag: e.layer ? e.layer.name : 'Untagged',
          size_inches: [bb.width.to_f.round(2), bb.height.to_f.round(2), bb.depth.to_f.round(2)],
          center_inches: [bb.center.x.to_f.round(2), bb.center.y.to_f.round(2), bb.center.z.to_f.round(2)]
        }
      end

      selection_summary = model.selection.to_a.first(25).map do |e|
        bb = e.respond_to?(:bounds) ? e.bounds : nil
        item = { id: e.entityID, type: e.typename, name: entity_display_name(e) }
        if bb && bb.valid?
          item[:size_inches] = [bb.width.to_f.round(2), bb.height.to_f.round(2), bb.depth.to_f.round(2)]
        end
        item
      end

      cam = model.active_view.camera
      {
        title: model.title.empty? ? 'Untitled' : model.title,
        path: model.path,
        units: unit_name,
        active_entities_counts: counts,
        top_objects_sample: top_objects,
        selection_count: model.selection.count,
        selection_sample: selection_summary,
        tags: model.layers.map(&:name).first(50),
        materials: model.materials.map(&:display_name).first(50),
        scenes: model.pages.map(&:name).first(30),
        camera: {
          eye: cam.eye.to_a.map { |v| v.to_f.round(2) },
          target: cam.target.to_a.map { |v| v.to_f.round(2) },
          fov: cam.perspective? ? cam.fov.round(2) : nil,
          perspective: cam.perspective?
        }
      }
    rescue StandardError => e
      { error: "Failed to inspect model: #{e.message}" }
    end

    def self.list_mentions
      model = Sketchup.active_model
      return { ok: false, error: 'No active model.' } unless model

      objects = []
      model.active_entities.each do |e|
        next unless e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)
        objects << { id: e.entityID, label: entity_display_name(e), kind: e.typename }
        break if objects.length >= 60
      end

      {
        ok: true,
        selection_count: model.selection.count,
        objects: objects,
        tags: model.layers.map(&:name).first(40),
        scenes: model.pages.map(&:name).first(30),
        materials: model.materials.map(&:display_name).first(40)
      }
    rescue StandardError => e
      { ok: false, error: e.message }
    end

    def self.resolve_targets(entity_ids)
      model = Sketchup.active_model
      return [] unless model

      ids = Array(entity_ids).map(&:to_i).reject(&:zero?)
      if ids.empty?
        model.selection.to_a
      else
        id_set = ids.each_with_object({}) { |id, h| h[id] = true }
        found = []
        model.active_entities.each { |e| found << e if id_set[e.entityID] }
        if found.empty?
          model.entities.each { |e| found << e if id_set[e.entityID] }
        end
        found
      end
    end

    def self.select_and_zoom(entity_ids)
      model = Sketchup.active_model
      return { ok: false, error: 'No active model.' } unless model

      targets = resolve_targets(entity_ids)
      return { ok: false, error: 'No matching entities found.' } if targets.empty?

      model.selection.clear
      model.selection.add(targets)
      model.active_view.zoom(targets)
      { ok: true, selected_count: targets.length, ids: targets.map(&:entityID) }
    rescue StandardError => e
      { ok: false, error: e.message }
    end

    def self.transform_entities(args)
      model = Sketchup.active_model
      return { ok: false, error: 'No active model.' } unless model

      targets = resolve_targets(args['entity_ids'])
      return { ok: false, error: 'No entities selected or matched by entity_ids.' } if targets.empty?

      move = args['move_inches']
      rot_deg = args['rotate_z_deg']
      scale = args['scale']
      copies = args['copy_count'].to_i

      model.start_operation('Local AI Transform', true)
      begin
        created_ids = []
        if copies > 0
          dx, dy, dz = move.is_a?(Array) ? move.map(&:to_f) : [0.0, 0.0, 0.0]
          (1..copies).each do |i|
            targets.each do |ent|
              next unless ent.is_a?(Sketchup::Group) || ent.is_a?(Sketchup::ComponentInstance)
              dup_ent = if ent.is_a?(Sketchup::Group)
                          ent.copy
                        else
                          model.active_entities.add_instance(ent.definition, ent.transformation)
                        end
              t = Geom::Transformation.translation([dx * i, dy * i, dz * i])
              dup_ent.transform!(t)
              if rot_deg && rot_deg.to_f != 0.0
                c = dup_ent.bounds.center
                dup_ent.transform!(Geom::Transformation.rotation(c, Z_AXIS, (rot_deg.to_f * i).degrees))
              end
              created_ids << dup_ent.entityID
            end
          end
        else
          targets.each do |ent|
            center = ent.respond_to?(:bounds) ? ent.bounds.center : ORIGIN
            if scale
              sx, sy, sz = scale.is_a?(Array) ? scale.map(&:to_f) : [scale.to_f, scale.to_f, scale.to_f]
              sx = 1.0 if sx == 0.0
              sy = 1.0 if sy == 0.0
              sz = 1.0 if sz == 0.0
              ent.transform!(Geom::Transformation.scaling(center, sx, sy, sz))
            end
            if rot_deg && rot_deg.to_f != 0.0
              ent.transform!(Geom::Transformation.rotation(center, Z_AXIS, rot_deg.to_f.degrees))
            end
            if move.is_a?(Array) && move.length == 3
              ent.transform!(Geom::Transformation.translation(move.map(&:to_f)))
            end
          end
        end
        model.commit_operation
        model.active_view.invalidate
        { ok: true, affected: targets.length, created_ids: created_ids }
      rescue StandardError => e
        model.abort_operation
        { ok: false, error: e.message }
      end
    end

    def self.paint_entities(args)
      model = Sketchup.active_model
      return { ok: false, error: 'No active model.' } unless model

      targets = resolve_targets(args['entity_ids'])
      return { ok: false, error: 'No entities selected or matched.' } if targets.empty?

      color_or_mat = args['material_or_hex'].to_s.strip
      return { ok: false, error: 'Provide material_or_hex (material name or #RRGGBB).' } if color_or_mat.empty?

      model.start_operation('Local AI Paint', true)
      begin
        mat = model.materials[color_or_mat]
        unless mat
          mat_name = args['new_material_name'].to_s.strip
          mat_name = "AI_#{color_or_mat.delete('#')}" if mat_name.empty?
          mat = model.materials[mat_name] || model.materials.add(mat_name)
          mat.color = color_or_mat
        end

        count = 0
        targets.each do |e|
          next unless e.respond_to?(:material=)
          e.material = mat
          count += 1
        end
        model.commit_operation
        model.active_view.invalidate
        { ok: true, painted: count, material: mat.display_name }
      rescue StandardError => e
        model.abort_operation
        { ok: false, error: e.message }
      end
    end

    def self.manage_scenes(args)
      model = Sketchup.active_model
      return { ok: false, error: 'No active model.' } unless model

      action = (args['action'] || 'list').to_s.downcase
      name = args['name'].to_s.strip
      std_view = args['standard_view'].to_s.downcase

      case action
      when 'list'
        { ok: true, scenes: model.pages.map(&:name), active: model.pages.selected_page&.name }
      when 'switch'
        page = model.pages[name]
        return { ok: false, error: "Scene '#{name}' not found." } unless page
        model.pages.selected_page = page
        { ok: true, switched_to: page.name }
      when 'create', 'update'
        model.start_operation('Local AI Scene', true)
        apply_standard_view(std_view) unless std_view.empty?
        page = model.pages[name] if !name.empty? && action == 'update'
        page ||= model.pages.add(name.empty? ? "Scene #{model.pages.count + 1}" : name)
        page.update
        model.commit_operation
        { ok: true, scene: page.name }
      when 'delete'
        page = model.pages[name]
        return { ok: false, error: "Scene '#{name}' not found." } unless page
        model.start_operation('Delete Scene', true)
        model.pages.erase(page)
        model.commit_operation
        { ok: true, deleted: name }
      when 'view'
        apply_standard_view(std_view.empty? ? 'iso' : std_view)
        { ok: true, view: std_view }
      else
        { ok: false, error: "Unsupported scene action: #{action}" }
      end
    rescue StandardError => e
      { ok: false, error: e.message }
    end

    def self.apply_standard_view(v)
      actions = {
        'top' => 'viewTop:',
        'bottom' => 'viewBottom:',
        'front' => 'viewFront:',
        'back' => 'viewBack:',
        'left' => 'viewLeft:',
        'right' => 'viewRight:',
        'iso' => 'viewIso:',
        'zoom_extents' => 'viewZoomExtents:'
      }
      Sketchup.send_action(actions[v]) if actions[v]
      Sketchup.active_model.active_view.zoom_extents if v == 'zoom_extents' || actions[v]
    end

    def self.create_extension(args)
      ext_id = args['extension_id'].to_s.downcase.gsub(/[^a-z0-9_]/, '_')
      display = args['display_name'].to_s.strip
      desc = args['description'].to_s.strip
      ruby_code = args['ruby_code'].to_s

      return { ok: false, error: 'extension_id and ruby_code are required.' } if ext_id.empty? || ruby_code.strip.empty?
      display = ext_id.split('_').map(&:capitalize).join(' ') if display.empty?

      plugins_dir = Sketchup.find_support_file('Plugins')
      return { ok: false, error: 'Could not locate SketchUp Plugins folder.' } unless plugins_dir

      loader_rb = File.join(plugins_dir, "#{ext_id}.rb")
      sub_dir = File.join(plugins_dir, ext_id)
      main_rb = File.join(sub_dir, 'main.rb')
      FileUtils.mkdir_p(sub_dir)

      mod_name = "CustomExt_#{ext_id.split('_').map(&:capitalize).join}"
      loader_src = <<~RUBY
        # frozen_string_literal: true
        require 'sketchup.rb'
        require 'extensions.rb'

        module #{mod_name}
          unless const_defined?(:EXTENSION, false)
            EXTENSION = SketchupExtension.new(#{display.inspect}, File.join(__dir__, #{ext_id.inspect}, 'main'))
            EXTENSION.description = #{desc.inspect}
            EXTENSION.version     = '1.0.0'
            EXTENSION.creator     = 'Local AI Studio 2'
            Sketchup.register_extension(EXTENSION, true)
          end
        end
      RUBY

      File.write(loader_rb, loader_src, encoding: 'UTF-8')
      File.write(main_rb, ruby_code, encoding: 'UTF-8')

      load loader_rb
      load main_rb
      { ok: true, extension_id: ext_id, display_name: display, loader: loader_rb, main: main_rb }
    rescue Exception => e # rubocop:disable Lint/RescueException
      { ok: false, error: "#{e.class}: #{e.message}" }
    end

    def self.export_to_layout(args)
      model = Sketchup.active_model
      return { ok: false, error: 'No active SketchUp model.' } unless model
      return { ok: false, error: 'Please save your .skp model first before exporting to LayOut.' } if model.path.to_s.empty?
      return { ok: false, error: 'Layout Ruby API is unavailable in this SketchUp session.' } unless defined?(Layout::Document)

      default_name = File.basename(model.path, '.skp') + '_sheets.layout'
      out_path = args['output_path'].to_s.strip
      if out_path.empty?
        out_path = File.join(File.dirname(model.path), default_name)
      end

      doc = Layout::Document.new
      scenes = model.pages.to_a
      bounds = Geom::Bounds2d.new(0.5, 0.5, 10.0, 7.5)

      if scenes.empty?
        vp = Layout::SketchUpModel.new(model.path, bounds)
        doc.add_entity(vp, doc.layers.first, doc.pages.first)
      else
        scenes.each_with_index do |sc, idx|
          page = idx == 0 ? doc.pages.first : doc.pages.add(sc.name)
          page.name = sc.name
          vp = Layout::SketchUpModel.new(model.path, bounds)
          vp.current_scene = idx + 1
          doc.add_entity(vp, doc.layers.first, page)
        end
      end

      doc.save(out_path)
      { ok: true, path: out_path, pages: doc.pages.length }
    rescue StandardError => e
      { ok: false, error: "LayOut export failed: #{e.message}" }
    end

    def self.run_ruby(code, operation_name = 'Local AI Action')
      model = Sketchup.active_model
      return { ok: false, error: 'No active SketchUp model.' } unless model

      stdout_buf = StringIO.new
      old_stdout = $stdout
      op_started = false

      begin
        $stdout = stdout_buf
        op_started = model.start_operation(operation_name.to_s, true)
        sandbox = Object.new
        result = sandbox.instance_eval(code.to_s, '(local_ai_ruby)', 1)
        model.commit_operation if op_started
        op_started = false
        model.active_view.invalidate
        {
          ok: true,
          result: safe_inspect(result),
          stdout: stdout_buf.string[0, 8000]
        }
      rescue Exception => e # rubocop:disable Lint/RescueException
        model.abort_operation if op_started
        {
          ok: false,
          error: "#{e.class}: #{e.message}",
          stdout: stdout_buf.string[0, 4000],
          backtrace: (e.backtrace || []).first(8)
        }
      ensure
        $stdout = old_stdout
      end
    end

    def self.undo_last
      Sketchup.undo
      { ok: true, message: 'Undid last SketchUp operation.' }
    rescue StandardError => e
      { ok: false, error: e.message }
    end

    def self.capture_viewport_png(width = 1024, height = 768)
      model = Sketchup.active_model
      return { ok: false, error: 'No active SketchUp model.' } unless model

      view = model.active_view
      w = width.to_i
      h = height.to_i
      w = view.vpwidth if w <= 0
      h = view.vpheight if h <= 0
      w = [[w, 256].max, 2048].min
      h = [[h, 256].max, 2048].min

      dir = File.join(Dir.tmpdir, 'local_ai_studio')
      FileUtils.mkdir_p(dir)
      filename = File.join(dir, "viewport_#{Time.now.to_i}_#{rand(1000)}.png")

      ok = view.write_image(
        filename: filename, width: w, height: h,
        antialias: true, transparent: false
      )
      return { ok: false, error: 'view.write_image failed.' } unless ok && File.exist?(filename)

      raw = File.binread(filename)
      { ok: true, path: filename, width: w, height: h, base64: Base64.strict_encode64(raw) }
    rescue StandardError => e
      { ok: false, error: e.message }
    end

    def self.save_base64_png(base64_data, default_name = nil)
      raw = Base64.decode64(base64_data.to_s.sub(%r{\Adata:image/[^;]+;base64,}, ''))
      default_name ||= "ai_render_#{Time.now.strftime('%Y%m%d_%H%M%S')}.png"
      dest = UI.savepanel('Save AI Render Image', '', default_name)
      return { ok: false, cancelled: true } unless dest

      dest = "#{dest}.png" unless dest.downcase.end_with?('.png')
      File.binwrite(dest, raw)
      { ok: true, path: dest }
    rescue StandardError => e
      { ok: false, error: e.message }
    end

    def self.add_render_as_scene(base64_data, scene_name = nil)
      model = Sketchup.active_model
      return { ok: false, error: 'No active SketchUp model.' } unless model

      raw = Base64.decode64(base64_data.to_s.sub(%r{\Adata:image/[^;]+;base64,}, ''))
      dir = File.join(Dir.tmpdir, 'local_ai_studio')
      FileUtils.mkdir_p(dir)
      stamp = Time.now.strftime('%Y%m%d_%H%M%S')
      img_path = File.join(dir, "render_#{stamp}.png")
      File.binwrite(img_path, raw)

      scene_title = (scene_name.to_s.strip.empty? ? "AI Render #{stamp}" : scene_name.to_s.strip)
      view = model.active_view
      cam = view.camera

      model.start_operation('Add AI Render Scene', true)
      begin
        tag_name = "AI_Render_#{stamp}"
        tag = model.layers.add(tag_name)

        dir_vec = cam.direction.normalize
        up_vec = cam.up.normalize
        right_vec = dir_vec.cross(up_vec).normalize
        true_up = right_vec.cross(dir_vec).normalize

        dist = [cam.eye.distance(cam.target) * 0.5, 120.0].max
        fov_rad = (cam.perspective? ? cam.fov : 35.0) * Math::PI / 180.0
        plane_h = 2.0 * dist * Math.tan(fov_rad / 2.0)
        aspect = view.vpwidth.to_f / [view.vpheight.to_f, 1.0].max
        plane_w = plane_h * aspect

        center = cam.eye.offset(dir_vec, dist)
        origin = center.offset(right_vec, -plane_w / 2.0).offset(true_up, -plane_h / 2.0)

        grp = model.entities.add_group
        grp.name = scene_title
        grp.layer = tag

        img = grp.entities.add_image(img_path, ORIGIN, plane_w)
        if img && img.height > 0
          scale_y = plane_h / img.height
          img.transform!(Geom::Transformation.scaling(ORIGIN, 1.0, scale_y, 1.0))
        end

        xform = Geom::Transformation.axes(origin, right_vec, true_up, dir_vec.reverse)
        grp.transform!(xform)

        model.pages.each { |pg| pg.set_visibility(tag, false) }

        page = model.pages.add(scene_title)
        page.set_visibility(tag, true)
        page.use_camera = true
        page.use_hidden_layers = true
        page.update

        model.commit_operation
        view.invalidate
        { ok: true, scene: scene_title, tag: tag_name, path: img_path }
      rescue StandardError => e
        model.abort_operation
        { ok: false, error: e.message }
      end
    end

    def self.entity_display_name(e)
      if e.is_a?(Sketchup::ComponentInstance)
        e.name.to_s.empty? ? e.definition.name : "#{e.name} (#{e.definition.name})"
      elsif e.respond_to?(:name) && !e.name.to_s.empty?
        e.name
      else
        "#{e.typename}##{e.entityID}"
      end
    end

    def self.safe_inspect(val)
      str = val.inspect
      str.length > 2000 ? "#{str[0, 2000]}..." : str
    rescue StandardError
      val.to_s[0, 2000]
    end
  end
end
