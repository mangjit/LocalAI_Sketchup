# frozen_string_literal: true

require 'json'
require 'base64'
require 'stringio'
require 'tmpdir'
require 'fileutils'

module LocalAIStudio
  module SketchUpTools
    ARCH_NAME_REGEX = /\b(wall|walls|slab|slabs|floor|floors|ceiling|ceilings|roof|roofs|stair|stairs|staircase|beam|beams|column|columns|parapet|shell|structure|structural|facade|door|doors|window|windows|opening|openings|foundation|plinth|downslab|external|boundary)\b/i

    # ------------------------------------------------------------------
    # Geometry & Hierarchy Helpers (Always unambiguous X, Y, Z in inches)
    # ------------------------------------------------------------------

    def self.world_bounds(entity, parent_tr = IDENTITY)
      return nil unless entity && entity.valid? && entity.respond_to?(:bounds)

      lb = entity.bounds
      return nil unless lb && lb.valid?

      if parent_tr == IDENTITY
        bb = lb
      else
        bb = Geom::BoundingBox.new
        8.times { |i| bb.add(lb.corner(i).transform(parent_tr)) }
      end
      bb
    end

    def self.bounds_hash(bb)
      return nil unless bb && bb.valid?

      min_x = bb.min.x.to_f
      min_y = bb.min.y.to_f
      min_z = bb.min.z.to_f
      max_x = bb.max.x.to_f
      max_y = bb.max.y.to_f
      max_z = bb.max.z.to_f

      {
        min_xyz: [min_x.round(2), min_y.round(2), min_z.round(2)],
        max_xyz: [max_x.round(2), max_y.round(2), max_z.round(2)],
        size_xyz: [(max_x - min_x).round(2), (max_y - min_y).round(2), (max_z - min_z).round(2)],
        center_xyz: [((min_x + max_x) * 0.5).round(2), ((min_y + max_y) * 0.5).round(2), ((min_z + max_z) * 0.5).round(2)]
      }
    end

    def self.container_entities(entity)
      if entity.is_a?(Sketchup::Group)
        entity.entities
      elsif entity.is_a?(Sketchup::ComponentInstance) && entity.definition
        entity.definition.entities
      else
        nil
      end
    end

    def self.container_counts(entity)
      ents = container_entities(entity)
      return { faces: 0, edges: 0, sub_groups: 0, sub_components: 0 } unless ents

      faces = 0
      edges = 0
      sub_groups = 0
      sub_components = 0
      ents.each do |c|
        case c
        when Sketchup::Face then faces += 1
        when Sketchup::Edge then edges += 1
        when Sketchup::Group then sub_groups += 1
        when Sketchup::ComponentInstance then sub_components += 1
        end
      end
      { faces: faces, edges: edges, sub_groups: sub_groups, sub_components: sub_components }
    end

    def self.architectural_classification(entity, bb, counts = nil)
      counts ||= container_counts(entity)
      name = entity_display_name(entity)
      tag = entity.respond_to?(:layer) && entity.layer ? entity.layer.name : ''
      combined = "#{name} #{tag}"

      if combined.match?(ARCH_NAME_REGEX)
        return { likely_architectural: true, reason: "Name/tag matches architectural element (#{name} / #{tag})" }
      end

      if bb && bb.valid?
        dx = (bb.max.x - bb.min.x).to_f
        dy = (bb.max.y - bb.min.y).to_f
        dz = (bb.max.z - bb.min.z).to_f
        pure_raw = counts[:sub_groups] == 0 && counts[:sub_components] == 0 && counts[:faces] >= 6
        if pure_raw && dz >= 78.0
          return { likely_architectural: true, reason: "Full-height raw-geometry shell (#{dz.round(1)}\" tall, #{counts[:faces]} faces, 0 sub-groups — likely room walls/partition)" }
        end
        if pure_raw && dx >= 120.0 && dy >= 120.0
          return { likely_architectural: true, reason: "Large raw-geometry footprint (#{dx.round(1)}\" x #{dy.round(1)}\", #{counts[:faces]} faces — likely floor/slab/room shell)" }
        end
      end

      { likely_architectural: false, reason: nil }
    end

    def self.walk_containers(entities, parent_tr = IDENTITY, path = [], depth = 0, max_depth = 4, descend_components: false, &block)
      return unless entities && depth <= max_depth

      entities.each do |e|
        next unless e.valid? && (e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance))

        bb = world_bounds(e, parent_tr)
        name = entity_display_name(e)
        cur_path = path + [name]
        yield(e, parent_tr, bb, cur_path, depth)

        if depth < max_depth && (e.is_a?(Sketchup::Group) || descend_components)
          sub = container_entities(e)
          if sub
            child_tr = parent_tr * e.transformation
            walk_containers(sub, child_tr, cur_path, depth + 1, max_depth, descend_components: descend_components, &block)
          end
        end
      end
    end

    def self.find_entity_record_by_id(model, target_id, max_depth = 6)
      tid = target_id.to_i
      return nil if tid == 0 || !model

      found = nil
      walk_containers(model.entities, IDENTITY, [], 0, max_depth) do |e, ptr, bb, path, depth|
        if e.entityID == tid
          found = { entity: e, parent_tr: ptr, bounds: bb, path: path, depth: depth }
          break
        end
      end
      found
    end

    def self.visible_in_model?(entity)
      return false unless entity && entity.valid?
      return false if entity.hidden?
      return false if entity.respond_to?(:layer) && entity.layer && !entity.layer.visible?
      true
    end

    def self.aabb_overlap_dims(bb1, bb2)
      return nil unless bb1 && bb2 && bb1.valid? && bb2.valid?

      ox = [bb1.max.x, bb2.max.x].min - [bb1.min.x, bb2.min.x].max
      oy = [bb1.max.y, bb2.max.y].min - [bb1.min.y, bb2.min.y].max
      oz = [bb1.max.z, bb2.max.z].min - [bb1.min.z, bb2.min.z].max
      return nil if ox <= 0.0 || oy <= 0.0 || oz <= 0.0

      [ox.to_f, oy.to_f, oz.to_f]
    end

    def self.aabb_encloses?(outer_bb, inner_bb, tol = 0.5)
      outer_bb.min.x <= inner_bb.min.x + tol && outer_bb.max.x >= inner_bb.max.x - tol &&
        outer_bb.min.y <= inner_bb.min.y + tol && outer_bb.max.y >= inner_bb.max.y - tol &&
        outer_bb.min.z <= inner_bb.min.z + tol && outer_bb.max.z >= inner_bb.max.z - tol
    end

    # Checks if a target AABB actually intersects any face inside a hollow raw-face shell (e.g. walls)
    def self.intersects_shell_faces?(shell_entity, shell_parent_tr, target_bb, tol = 0.5)
      ents = container_entities(shell_entity)
      return { hit: true, max_overlap: nil } unless ents

      faces = ents.grep(Sketchup::Face)
      return { hit: false } if faces.empty?
      # Guard against massive high-poly meshes (> 600 faces): fall back to AABB unless enclosing
      return { hit: !aabb_encloses?(world_bounds(shell_entity, shell_parent_tr), target_bb), max_overlap: nil } if faces.length > 600

      full_tr = shell_parent_tr * shell_entity.transformation
      best = nil
      best_vol = 0.0

      faces.each do |face|
        fbb = Geom::BoundingBox.new
        face.vertices.each { |v| fbb.add(v.position.transform(full_tr)) }
        next unless fbb.valid?

        # Expand flat face bbox slightly only on its zero-thickness axis so plane clipping is caught
        fmin_x, fmax_x = fbb.min.x.to_f, fbb.max.x.to_f
        fmin_y, fmax_y = fbb.min.y.to_f, fbb.max.y.to_f
        fmin_z, fmax_z = fbb.min.z.to_f, fbb.max.z.to_f

        ox = [target_bb.max.x.to_f, fmax_x].min - [target_bb.min.x.to_f, fmin_x].max
        oy = [target_bb.max.y.to_f, fmax_y].min - [target_bb.min.y.to_f, fmin_y].max
        oz = [target_bb.max.z.to_f, fmax_z].min - [target_bb.min.z.to_f, fmin_z].max

        # Plane-penetration check: if face is axis-aligned plane (e.g., wall face at X=255.4),
        # check whether target actually crosses through the plane by > tol!
        x_thick = (fmax_x - fmin_x)
        y_thick = (fmax_y - fmin_y)
        z_thick = (fmax_z - fmin_z)

        x_hit = if x_thick < 0.1
                  fmin_x > target_bb.min.x.to_f + tol && fmin_x < target_bb.max.x.to_f - tol
                else
                  ox > tol
                end
        y_hit = if y_thick < 0.1
                  fmin_y > target_bb.min.y.to_f + tol && fmin_y < target_bb.max.y.to_f - tol
                else
                  oy > tol
                end
        z_hit = if z_thick < 0.1
                  fmin_z > target_bb.min.z.to_f + tol && fmin_z < target_bb.max.z.to_f - tol
                else
                  oz > tol
                end

        next unless x_hit && y_hit && z_hit

        pen_x = x_thick < 0.1 ? [fmin_x - target_bb.min.x.to_f, target_bb.max.x.to_f - fmin_x].min : ox
        pen_y = y_thick < 0.1 ? [fmin_y - target_bb.min.y.to_f, target_bb.max.y.to_f - fmin_y].min : oy
        pen_z = z_thick < 0.1 ? [fmin_z - target_bb.min.z.to_f, target_bb.max.z.to_f - fmin_z].min : oz
        vol = [pen_x, 0.1].max * [pen_y, 0.1].max * [pen_z, 0.1].max
        if vol > best_vol
          best_vol = vol
          best = [pen_x.round(2), pen_y.round(2), pen_z.round(2)]
        end
      end

      best ? { hit: true, overlap_xyz: best } : { hit: false }
    end

    def self.summarize_entity(entity, parent_tr, bb, path, depth)
      counts = container_counts(entity)
      arch = architectural_classification(entity, bb, counts)
      bh = bounds_hash(bb) || {}
      out = {
        id: entity.entityID,
        type: entity.typename,
        name: entity_display_name(entity),
        tag: entity.layer ? entity.layer.name : 'Untagged',
        depth: depth,
        path: path.join(' > '),
        min_xyz: bh[:min_xyz],
        max_xyz: bh[:max_xyz],
        size_xyz: bh[:size_xyz],
        faces: counts[:faces],
        sub_groups: counts[:sub_groups],
        sub_components: counts[:sub_components]
      }
      if arch[:likely_architectural]
        out[:likely_architectural] = true
        out[:architectural_reason] = arch[:reason]
      end
      out
    end

    # ------------------------------------------------------------------
    # Context & Pre-Resolution of @Mentions
    # ------------------------------------------------------------------

    # Compact ~2-4 KB overview automatically injected into Step 0 system prompt (prevents huge prompt timeouts)
    def self.get_model_overview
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
      packages = []

      ents.each do |e|
        counts[e.typename] += 1
        next unless e.is_a?(Sketchup::Group) && packages.length < 20
        cc = container_counts(e)
        if (cc[:sub_groups] + cc[:sub_components]) >= 2
          packages << {
            id: e.entityID,
            name: entity_display_name(e),
            tag: e.layer ? e.layer.name : 'Untagged',
            sub_groups: cc[:sub_groups],
            sub_components: cc[:sub_components]
          }
        end
      end

      selection_summary = model.selection.to_a.first(10).map do |e|
        bb = e.respond_to?(:bounds) ? e.bounds : nil
        bh = bounds_hash(bb) || {}
        { id: e.entityID, name: entity_display_name(e), tag: e.respond_to?(:layer) && e.layer ? e.layer.name : 'Untagged', min_xyz: bh[:min_xyz], max_xyz: bh[:max_xyz] }
      end

      {
        title: model.title.empty? ? 'Untitled' : model.title,
        units: unit_name,
        note: 'All coordinates are world [X,Y,Z] in INCHES. Use find_entities / inspect_entity to query rooms and nested furniture.',
        counts: counts,
        multi_group_containers: packages,
        selection_count: model.selection.count,
        selection: selection_summary,
        tags: model.layers.map(&:name).first(60),
        scenes: model.pages.map(&:name).first(25),
        materials_count: model.materials.count
      }
    rescue StandardError => e
      { error: "Failed to build model overview: #{e.message}" }
    end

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
      nested_packages = []

      ents.each do |e|
        type_name = e.typename
        counts[type_name] += 1
        next unless e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)

        bb = e.bounds
        bh = bounds_hash(bb) || {}
        c_counts = container_counts(e)
        arch = architectural_classification(e, bb, c_counts)
        name = entity_display_name(e)

        if top_objects.length < 80
          item = {
            id: e.entityID,
            type: type_name,
            name: name,
            tag: e.layer ? e.layer.name : 'Untagged',
            min_xyz: bh[:min_xyz],
            max_xyz: bh[:max_xyz]
          }
          item[:sub_groups] = c_counts[:sub_groups] if c_counts[:sub_groups] > 0
          item[:arch] = true if arch[:likely_architectural]
          top_objects << item
        end

        # Surface direct children of container packages (e.g., AI_Interior_Design_Package)
        if (c_counts[:sub_groups] + c_counts[:sub_components]) >= 2 && nested_packages.length < 30
          sub = container_entities(e)
          ptr = e.transformation
          sub.each do |child|
            break if nested_packages.length >= 60
            next unless child.is_a?(Sketchup::Group) || child.is_a?(Sketchup::ComponentInstance)

            cbb = world_bounds(child, ptr)
            cbh = bounds_hash(cbb) || {}
            cc = container_counts(child)
            nested_packages << {
              id: child.entityID,
              parent_id: e.entityID,
              path: "#{name} > #{entity_display_name(child)}",
              tag: child.layer ? child.layer.name : 'Untagged',
              min_xyz: cbh[:min_xyz],
              max_xyz: cbh[:max_xyz],
              size_xyz: cbh[:size_xyz],
              sub_groups: cc[:sub_groups],
              sub_components: cc[:sub_components]
            }
          end
        end
      end

      selection_summary = model.selection.to_a.first(25).map do |e|
        bb = e.respond_to?(:bounds) ? e.bounds : nil
        bh = bounds_hash(bb) || {}
        {
          id: e.entityID,
          type: e.typename,
          name: entity_display_name(e),
          tag: e.respond_to?(:layer) && e.layer ? e.layer.name : 'Untagged',
          min_xyz: bh[:min_xyz],
          max_xyz: bh[:max_xyz],
          size_xyz: bh[:size_xyz]
        }
      end

      cam = model.active_view.camera
      {
        title: model.title.empty? ? 'Untitled' : model.title,
        path: model.path,
        units: unit_name,
        coordinate_note: 'All bounds are world-space [X, Y, Z] in INCHES (Z is vertical elevation).',
        active_entities_counts: counts,
        top_objects_returned: top_objects.length,
        top_objects: top_objects,
        nested_children_preview: nested_packages,
        selection_count: model.selection.count,
        selection_sample: selection_summary,
        tags: model.layers.map(&:name).first(80),
        materials_count: model.materials.count,
        materials_sample: model.materials.map(&:display_name).first(40),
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

    def self.resolve_prompt_mentions(prompt)
      model = Sketchup.active_model
      return nil unless model && !prompt.to_s.strip.empty?

      resolved = {}
      p_str = prompt.to_s

      # 1. Resolve @[Name #ID] mentions
      entity_ids = p_str.scan(/@\[[^\]]+?#(\d+)\]/).flatten.map(&:to_i).uniq
      unless entity_ids.empty?
        resolved[:mentioned_entities] = entity_ids.first(8).map { |id| inspect_entity({ 'entity_id' => id, 'include_nearby' => true }) }
      end

      # 2. Resolve @Tag:... (match longest existing layer name first so spaces in tag names work!)
      if p_str.include?('@Tag:')
        layer_names = model.layers.map(&:name).sort_by { |n| -n.length }
        matched_tags = []
        p_str.scan(/@Tag:([^\n\r]+)/).flatten.each do |tail|
          found_tag = layer_names.find { |ln| tail.downcase.start_with?(ln.downcase) }
          matched_tags << found_tag if found_tag
        end
        matched_tags.uniq!
        unless matched_tags.empty?
          resolved[:mentioned_tags] = matched_tags.first(3).map do |tname|
            ents = find_entities({ 'tag' => tname, 'include_nested' => true, 'limit' => 12 })
            nearby = []
            if ents[:ok] && ents[:matches].is_a?(Array)
              ents[:matches].first(2).each do |m|
                next unless m[:min_xyz] && m[:max_xyz]

                near = find_entities({
                  'region_min_xyz' => m[:min_xyz].map { |v| v - 6.0 },
                  'region_max_xyz' => m[:max_xyz].map { |v| v + 6.0 },
                  'include_nested' => true,
                  'max_depth' => 3,
                  'limit' => 35
                })
                nearby.concat(near[:matches]) if near[:ok] && near[:matches].is_a?(Array)
              end
            end
            compact = lambda do |x|
              h = { id: x[:id], name: x[:name], path: x[:path], tag: x[:tag], min_xyz: x[:min_xyz], max_xyz: x[:max_xyz] }
              h[:sub_groups] = x[:sub_groups] if x[:sub_groups].to_i > 0
              h[:arch] = true if x[:likely_architectural]
              h
            end
            {
              tag: tname,
              entities_on_tag: (ents[:matches] || []).map(&compact),
              nearby_in_region: nearby.uniq { |x| x[:id] }.first(22).map(&compact)
            }
          end
        end
      end

      resolved.empty? ? nil : resolved
    rescue StandardError => e
      { error: "Mention resolution error: #{e.message}" }
    end

    def self.list_mentions
      model = Sketchup.active_model
      return { ok: false, error: 'No active model.' } unless model

      objects = []
      walk_containers(model.entities, IDENTITY, [], 0, 2) do |e, _ptr, _bb, path, depth|
        break if objects.length >= 120
        label = depth == 0 ? entity_display_name(e) : path.join(' > ')
        objects << { id: e.entityID, label: label, kind: e.typename }
      end

      {
        ok: true,
        selection_count: model.selection.count,
        objects: objects,
        tags: model.layers.map(&:name).first(60),
        scenes: model.pages.map(&:name).first(30),
        materials: model.materials.map(&:display_name).first(40)
      }
    rescue StandardError => e
      { ok: false, error: e.message }
    end

    # ------------------------------------------------------------------
    # New Dedicated Spatial & Inspection Tools
    # ------------------------------------------------------------------

    def self.find_entities(args = {})
      model = Sketchup.active_model
      return { ok: false, error: 'No active model.' } unless model

      query = args['query'].to_s.strip.downcase
      tag_filter = args['tag'].to_s.strip.downcase
      type_filter = args['type'].to_s.strip.downcase
      include_nested = args.key?('include_nested') ? !!args['include_nested'] : true
      max_depth = include_nested ? [[(args['max_depth'] || 4).to_i, 1].max, 6].min : 0
      limit = [[(args['limit'] || 50).to_i, 1].max, 120].min

      rmin = args['region_min_xyz']
      rmax = args['region_max_xyz']
      use_region = rmin.is_a?(Array) && rmin.length == 3 && rmax.is_a?(Array) && rmax.length == 3
      if use_region
        region_bb = Geom::BoundingBox.new
        region_bb.add(rmin.map(&:to_f))
        region_bb.add(rmax.map(&:to_f))
      end

      matches = []
      total_scanned = 0

      walk_containers(model.entities, IDENTITY, [], 0, max_depth) do |e, ptr, bb, path, depth|
        total_scanned += 1
        next if !type_filter.empty? && e.typename.downcase != type_filter

        tag_name = e.layer ? e.layer.name : 'Untagged'
        if !tag_filter.empty? && !tag_name.downcase.include?(tag_filter)
          next
        end

        if !query.empty?
          haystack = "#{path.join(' ')} #{tag_name}".downcase
          tokens = query.split(/\s+/).reject(&:empty?)
          next unless tokens.all? { |tk| haystack.include?(tk) }
        end

        if use_region
          next unless bb && bb.valid? && aabb_overlap_dims(bb, region_bb)
        end

        matches << summarize_entity(e, ptr, bb, path, depth) if matches.length < limit
      end

      {
        ok: true,
        matched_count: matches.length,
        scanned_containers: total_scanned,
        matches: matches
      }
    rescue StandardError => e
      { ok: false, error: "find_entities failed: #{e.message}" }
    end

    def self.inspect_entity(args = {})
      model = Sketchup.active_model
      return { ok: false, error: 'No active model.' } unless model

      tid = args['entity_id'].to_i
      return { ok: false, error: 'entity_id is required.' } if tid == 0

      rec = find_entity_record_by_id(model, tid, 6)
      return { ok: false, error: "Entity ##{tid} not found." } unless rec

      e = rec[:entity]
      bb = rec[:bounds]
      summary = summarize_entity(e, rec[:parent_tr], bb, rec[:path], rec[:depth])

      # Direct children
      children = []
      sub = container_entities(e)
      if sub
        child_tr = rec[:parent_tr] * e.transformation
        sub.each do |c|
          next unless c.is_a?(Sketchup::Group) || c.is_a?(Sketchup::ComponentInstance)
          break if children.length >= 60

          cbb = world_bounds(c, child_tr)
          children << summarize_entity(c, child_tr, cbb, rec[:path] + [entity_display_name(c)], rec[:depth] + 1)
        end
      end

      nearby = []
      if args.fetch('include_nearby', true) && bb && bb.valid?
        margin = (args['margin_inches'] || 6.0).to_f
        expanded = Geom::BoundingBox.new
        expanded.add([bb.min.x - margin, bb.min.y - margin, bb.min.z - margin])
        expanded.add([bb.max.x + margin, bb.max.y + margin, bb.max.z + margin])

        my_prefix = rec[:path].join(' > ')
        walk_containers(model.entities, IDENTITY, [], 0, 3) do |other, optr, obb, opath, odepth|
          next if other.entityID == tid
          next unless visible_in_model?(other) && obb && obb.valid?
          opath_str = opath.join(' > ')
          next if opath_str.start_with?("#{my_prefix} > ")
          next unless aabb_overlap_dims(expanded, obb)

          nearby << summarize_entity(other, optr, obb, opath, odepth) if nearby.length < 35
        end
      end

      full_tr = rec[:parent_tr] * e.transformation
      orig = full_tr.origin.to_a.map { |v| v.to_f.round(2) }
      coord_hint = if orig == [0.0, 0.0, 0.0] && bb && bb.valid? && (bb.min.x.to_f.abs > 10.0 || bb.min.y.to_f.abs > 10.0)
                     "IMPORTANT: This group's local origin is [0, 0, 0] (IDENTITY). Draw new child geometry directly at WORLD coordinates inside X=#{bb.min.x.to_f.round(1)}..#{bb.max.x.to_f.round(1)}, Y=#{bb.min.y.to_f.round(1)}..#{bb.max.y.to_f.round(1)}, Z=#{bb.min.z.to_f.round(1)}..#{bb.max.z.to_f.round(1)} — do NOT draw at [0, 0, 0]!"
                   else
                     "Local origin of this group is at world #{orig.inspect}."
                   end

      summary.merge(
        ok: true,
        local_origin_xyz: orig,
        coord_hint: coord_hint,
        children_count: children.length,
        children: children,
        nearby_entities: nearby
      )
    rescue StandardError => e
      { ok: false, error: "inspect_entity failed: #{e.message}" }
    end

    def self.check_overlaps(args = {})
      model = Sketchup.active_model
      return { ok: false, error: 'No active model.' } unless model

      tol = [(args['tolerance_inches'] || 0.5).to_f, 0.05].max
      ignore_ids = Array(args['ignore_ids']).map(&:to_i).each_with_object({}) { |id, h| h[id] = true }

      targets = []
      if args['box_min_xyz'].is_a?(Array) && args['box_max_xyz'].is_a?(Array) &&
         args['box_min_xyz'].length == 3 && args['box_max_xyz'].length == 3
        bb = Geom::BoundingBox.new
        bb.add(args['box_min_xyz'].map(&:to_f))
        bb.add(args['box_max_xyz'].map(&:to_f))
        targets << { id: 0, name: 'TargetBox', path: 'TargetBox', bounds: bb }
      else
        ids = Array(args['entity_ids']).map(&:to_i).reject(&:zero?)
        ids = model.selection.to_a.map(&:entityID) if ids.empty?
        ids.each do |id|
          rec = find_entity_record_by_id(model, id, 6)
          next unless rec && rec[:bounds] && rec[:bounds].valid?
          targets << {
            id: id,
            name: entity_display_name(rec[:entity]),
            path: rec[:path].join(' > '),
            bounds: rec[:bounds]
          }
        end
      end

      return { ok: false, error: 'Provide entity_ids, box_min_xyz/box_max_xyz, or select entities first.' } if targets.empty?

      # Collect all visible leaf-ish containers + raw architectural shells across model
      candidates = []
      walk_containers(model.entities, IDENTITY, [], 0, 4) do |e, ptr, bb, path, depth|
        next unless visible_in_model?(e) && bb && bb.valid?
        counts = container_counts(e)
        arch = architectural_classification(e, bb, counts)
        # Skip pure wrapper groups that contain multiple room packages (we check their children instead!)
        next if counts[:faces] == 0 && (counts[:sub_groups] + counts[:sub_components]) > 0 && !arch[:likely_architectural]

        candidates << {
          entity: e,
          id: e.entityID,
          parent_tr: ptr,
          bounds: bb,
          name: entity_display_name(e),
          tag: e.layer ? e.layer.name : 'Untagged',
          path: path.join(' > '),
          depth: depth,
          counts: counts,
          arch: arch
        }
      end

      collisions = []
      targets.each do |t|
        t_path = t[:path]
        candidates.each do |c|
          next if c[:id] == t[:id] || ignore_ids[c[:id]]
          # Skip ancestor / descendant relationships
          next if !t_path.empty? && (c[:path].start_with?("#{t_path} > ") || t_path.start_with?("#{c[:path]} > "))

          ov = aabb_overlap_dims(t[:bounds], c[:bounds])
          next unless ov && ov[0] > tol && ov[1] > tol && ov[2] > tol

          # For raw-face architectural shells (walls/rooms), test actual face geometry so objects
          # sitting cleanly inside a room don't false-trigger against External_Wall or Powder_Vanity!
          if c[:arch][:likely_architectural] && c[:counts][:faces] > 0
            face_test = intersects_shell_faces?(c[:entity], c[:parent_tr], t[:bounds], tol)
            next unless face_test[:hit]
            ov = face_test[:overlap_xyz] || ov
          end

          obh = bounds_hash(c[:bounds]) || {}
          collisions << {
            target_id: t[:id],
            target_name: t[:name],
            collides_with_id: c[:id],
            collides_with_name: c[:name],
            collides_with_tag: c[:tag],
            likely_architectural: c[:arch][:likely_architectural],
            overlap_xyz: ov.map { |v| v.to_f.round(2) },
            other_min: obh[:min_xyz],
            other_max: obh[:max_xyz]
          }
          break if collisions.length >= 40
        end
      end

      {
        ok: true,
        checked_targets: targets.length,
        collision_count: collisions.length,
        clean: collisions.empty?,
        collisions: collisions
      }
    rescue StandardError => e
      { ok: false, error: "check_overlaps failed: #{e.message}" }
    end

    def self.delete_entities(args = {})
      model = Sketchup.active_model
      return { ok: false, error: 'No active model.' } unless model

      ids = Array(args['entity_ids']).map(&:to_i).reject(&:zero?)
      return { ok: false, error: 'entity_ids array is required.' } if ids.empty?

      allow_arch = !!args['allow_structural_delete']
      records = ids.map { |id| find_entity_record_by_id(model, id, 6) }.compact
      return { ok: false, error: 'No matching entities found for given entity_ids.' } if records.empty?

      blocked = []
      unless allow_arch
        records.each do |rec|
          arch = architectural_classification(rec[:entity], rec[:bounds])
          if arch[:likely_architectural]
            blocked << {
              id: rec[:entity].entityID,
              name: entity_display_name(rec[:entity]),
              tag: rec[:entity].layer ? rec[:entity].layer.name : 'Untagged',
              reason: arch[:reason],
              bounds: bounds_hash(rec[:bounds])
            }
          end
        end
      end

      unless blocked.empty?
        return {
          ok: false,
          blocked_reason: 'structural_protection',
          error: "Blocked deletion of #{blocked.length} architectural/wall element(s). Room walls and slabs cannot be deleted when updating furniture. Locate and update only the non-structural furniture sub-groups instead.",
          protected_entities: blocked
        }
      end

      model.start_operation('Local AI Delete', true)
      begin
        deleted_info = []
        parent_watchers = {}
        records.each do |rec|
          ent = rec[:entity]
          next unless ent && ent.valid?
          if rec[:depth] > 0 && rec[:path].length >= 2
            parent_name = rec[:path][-2]
            parent_ent = ent.parent.respond_to?(:instances) ? ent.parent.instances.first : nil
            if parent_ent && parent_ent.valid? && !parent_watchers.key?(parent_ent.entityID)
              gp_ent = parent_ent.parent.respond_to?(:instances) ? parent_ent.parent.instances.first : nil
              parent_watchers[parent_ent.entityID] = {
                entity: parent_ent,
                id: parent_ent.entityID,
                name: parent_name,
                grandparent_id: gp_ent && gp_ent.valid? ? gp_ent.entityID : nil,
                grandparent_name: rec[:path].length >= 3 ? rec[:path][-3] : 'Model Top-Level'
              }
            end
          end
          deleted_info << { id: ent.entityID, name: entity_display_name(ent), path: rec[:path].join(' > ') }
          ent.erase!
        end
        model.commit_operation
        model.active_view.invalidate

        auto_removed_parents = parent_watchers.values.select { |pw| !pw[:entity].valid? || pw[:entity].deleted? }.map do |pw|
          {
            id: pw[:id],
            name: pw[:name],
            note: "SketchUp automatically removed empty group '#{pw[:name]}' after all its children were deleted. Create a new '#{pw[:name]}' group inside #{pw[:grandparent_name]}#{pw[:grandparent_id] ? " (ID=#{pw[:grandparent_id]})" : ''}."
          }
        end

        res = { ok: true, deleted_count: deleted_info.length, deleted: deleted_info }
        res[:auto_removed_empty_parents] = auto_removed_parents unless auto_removed_parents.empty?
        res
      rescue StandardError => e
        model.abort_operation
        { ok: false, error: e.message }
      end
    end

    # ------------------------------------------------------------------
    # Target Resolution & Transform / Paint / Scenes
    # ------------------------------------------------------------------

    def self.resolve_targets(entity_ids)
      model = Sketchup.active_model
      return [] unless model

      ids = Array(entity_ids).map(&:to_i).reject(&:zero?)
      if ids.empty?
        model.selection.to_a
      else
        found = []
        if model.respond_to?(:find_entity_by_id)
          ids.each do |id|
            ent = model.find_entity_by_id(id)
            found << ent if ent && ent.valid?
          end
        end
        if found.empty?
          id_set = ids.each_with_object({}) { |id, h| h[id] = true }
          walk_containers(model.entities, IDENTITY, [], 0, 6) do |e, _ptr, _bb, _path, _depth|
            found << e if id_set[e.entityID]
          end
        end
        found
      end
    end

    def self.select_and_zoom(entity_ids)
      model = Sketchup.active_model
      return { ok: false, error: 'No active model.' } unless model

      targets = resolve_targets(entity_ids)
      return { ok: false, error: 'No matching entities found.' } if targets.empty?

      # Only entities in active_entities can be added to model.selection; for nested entities zoom to world bounds
      selectable = targets.select { |e| e.parent == model.active_entities.parent }
      model.selection.clear
      if !selectable.empty?
        model.selection.add(selectable)
        model.active_view.zoom(selectable)
      else
        bb = Geom::BoundingBox.new
        targets.each do |t|
          rec = find_entity_record_by_id(model, t.entityID, 6)
          bb.add(rec[:bounds]) if rec && rec[:bounds] && rec[:bounds].valid?
        end
        model.active_view.zoom(bb) if bb.valid?
      end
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
              parent_ents = ent.parent.respond_to?(:entities) ? ent.parent.entities : model.active_entities
              dup_ent = if ent.is_a?(Sketchup::Group)
                          ent.copy
                        else
                          parent_ents.add_instance(ent.definition, ent.transformation)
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

        check_ids = created_ids.empty? ? targets.map(&:entityID) : created_ids
        ov = check_overlaps({ 'entity_ids' => check_ids, 'tolerance_inches' => 0.5 })
        res = { ok: true, affected: targets.length, created_ids: created_ids }
        if ov[:ok] && ov[:collision_count].to_i > 0
          res[:overlap_warnings] = ov[:collisions].first(10)
        end
        res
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

    # ------------------------------------------------------------------
    # Undo-Safe Ruby Runner with Structural Delete Guardrail & Overlap Check
    # ------------------------------------------------------------------

    def self.run_ruby(code, operation_name = 'Local AI Action', allow_structural_delete: false)
      model = Sketchup.active_model
      return { ok: false, error: 'No active SketchUp model.' } unless model

      # Snapshot architectural groups/components + existing container IDs BEFORE execution
      protected_snapshot = []
      existing_ids = {}
      walk_containers(model.entities, IDENTITY, [], 0, 2) do |e, ptr, bb, path, depth|
        existing_ids[e.entityID] = true
        if !allow_structural_delete && depth <= 1
          arch = architectural_classification(e, bb)
          if arch[:likely_architectural]
            protected_snapshot << {
              entity: e,
              id: e.entityID,
              name: entity_display_name(e),
              tag: e.layer ? e.layer.name : 'Untagged',
              reason: arch[:reason],
              bounds: bounds_hash(bb)
            }
          end
        end
      end

      stdout_buf = StringIO.new
      old_stdout = $stdout
      op_started = false

      begin
        $stdout = stdout_buf
        op_started = model.start_operation(operation_name.to_s, true)
        sandbox = Object.new
        result = sandbox.instance_eval(code.to_s, '(local_ai_ruby)', 1)

        # Check if any protected architectural entity was deleted during this script
        unless allow_structural_delete
          deleted_arch = protected_snapshot.select { |s| !s[:entity].valid? || s[:entity].deleted? }
          unless deleted_arch.empty?
            model.abort_operation if op_started
            op_started = false
            model.active_view.invalidate
            info = deleted_arch.map do |d|
              { id: d[:id], name: d[:name], tag: d[:tag], reason: d[:reason], bounds: d[:bounds] }
            end
            return {
              ok: false,
              blocked_reason: 'structural_protection',
              error: "BLOCKED & ROLLED BACK: Script attempted to delete architectural/wall geometry (#{info.map { |d| d[:name] }.join(', ')}). Do NOT delete room walls/slabs when editing furniture! Use inspect_entity or find_entities to locate the actual furniture group (often nested inside an interiors package) and place new furniture inside the room's clear bounds at floor Z.",
              protected_entities: info,
              stdout: stdout_buf.string[0, 4000]
            }
          end
        end

        # Collect newly created containers (depth 0..2) and check overlaps BEFORE commit
        created = []
        walk_containers(model.entities, IDENTITY, [], 0, 2) do |e, ptr, bb, path, depth|
          next if existing_ids[e.entityID]
          bh = bounds_hash(bb) || {}
          created << {
            id: e.entityID,
            name: entity_display_name(e),
            path: path.join(' > '),
            min_xyz: bh[:min_xyz],
            max_xyz: bh[:max_xyz],
            size_xyz: bh[:size_xyz]
          }
        end

        ov = nil
        unless created.empty?
          created_paths = created.map { |c| c[:path] }
          leaf_new_ids = created.select do |c|
            !created_paths.any? { |p| p.start_with?("#{c[:path]} > ") }
          end.map { |c| c[:id] }.first(15)

          if !leaf_new_ids.empty?
            ov = check_overlaps({ 'entity_ids' => leaf_new_ids, 'tolerance_inches' => 0.5 })
          end
        end

        # Auto-rollback if newly created geometry has severe 3D collisions (> 1.5" on all 3 axes)
        if ov && ov[:ok] && ov[:collisions].is_a?(Array)
          severe = ov[:collisions].select do |c|
            ox, oy, oz = c[:overlap_xyz] || [0, 0, 0]
            ox.to_f > 1.5 && oy.to_f > 1.5 && oz.to_f > 1.5
          end
          unless severe.empty?
            model.abort_operation if op_started
            op_started = false
            model.active_view.invalidate
            return {
              ok: false,
              blocked_reason: 'collision_rollback',
              error: "AUTO-ROLLED BACK: Newly created geometry had #{severe.length} severe overlap(s)/wall-clip(s) (>1.5\" on all axes). Inspect created_entities vs overlap_warnings below — check that you used WORLD coordinates (not local [0,0,0]), placed furniture above floor Z, and reversed downward faces (`face.reverse! if face.normal.z < 0`) before `pushpull`, then retry.",
              created_entities: created.first(20),
              overlap_warnings: severe.first(10),
              stdout: stdout_buf.string[0, 4000]
            }
          end
        end

        model.commit_operation if op_started
        op_started = false
        model.active_view.invalidate

        response = {
          ok: true,
          result: safe_inspect(result),
          stdout: stdout_buf.string[0, 8000]
        }

        unless created.empty?
          response[:created_entities] = created.first(25)
          if ov && ov[:ok] && ov[:collision_count].to_i > 0
            response[:overlap_warnings] = ov[:collisions].first(10)
            response[:warning_note] = "Minor overlap warning (#{ov[:collision_count]} object(s), <=1.5\"). Verify placement if needed."
          end
        end

        response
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

    def self.undo_last(steps = 1)
      count = [[steps.to_i, 1].max, 25].min
      count.times { Sketchup.undo }
      msg = count == 1 ? 'Undid last SketchUp operation.' : "Undid last #{count} SketchUp operations (full AI turn)."
      { ok: true, undone: count, message: msg }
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
