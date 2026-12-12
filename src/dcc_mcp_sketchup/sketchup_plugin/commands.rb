# frozen_string_literal: true

require 'pathname'
require_relative 'verification'

module DccMcp
  module SketchupAdapter
    class Commands
      MAX_LIST_ITEMS = 500
      MAX_OPTION_KEYS = 64
      MAX_PROBE_SYMBOLS = 128
      MAX_TAKEOFF_IDS = 500
      MAX_TAKEOFF_GROUPS = 200
      MAX_TAKEOFF_CONTRIBUTORS = 20
      MAX_TAKEOFF_DEPTH = 64
      MAX_TAKEOFF_SHELL_FACES = 500
      MAX_TAKEOFF_OPENINGS = 200
      MAX_TAKEOFF_LOOP_VERTICES = 256
      TAKEOFF_RULE_VERSION = 'quantity-takeoff-v10'
      TAKEOFF_GROUP_KEYS = %w[tag material].freeze

      # One enumeration budget for an entire takeoff run. Every host item
      # pulled from a collection (roots, children, definition instances) draws
      # from the same counter, so a deep tree of individually small collections
      # cannot silently visit far more than the cap. Truncation is recorded at
      # the moment the cap is hit, never lost to an early return. The budget's
      # stop_reasons is the single source of truth for the run's truncation.
      class TakeoffBudget
        attr_reader :used, :stop_reasons

        def initialize(limit)
          @limit = limit
          @used = 0
          @stop_reasons = []
        end

        def consume
          if @used >= @limit
            stop('max_entities')
            false
          else
            @used += 1
            true
          end
        end

        def exhausted?
          @used >= @limit
        end

        def stop(reason)
          @stop_reasons << reason unless @stop_reasons.include?(reason)
        end
      end
      TAKEOFF_UNIT_SYMBOLS = {
        'inches' => 'in', 'feet' => 'ft', 'millimeters' => 'mm',
        'centimeters' => 'cm', 'meters' => 'm'
      }.freeze
      TAKEOFF_CALCULATION = {
        'face_area' => 'true 3D effective face area: outer polygon minus qualifying openings, computed in cubic space by the Newell normal method, scaled by the accumulated instance/group transform and converted to area_unit',
        'face_count' => 'count of drawable faces in scope',
        'edge_length' => 'sum of edge.length (inches) scaled along its real 3D direction from Edge#start/#end (Vertex#position in hosts) through the accumulated transform, then converted to length_unit',
        'solid_volume' => 'closed-shell signed-tetrahedron volume (cubic inches) over every face including inner opening walls. Inner loops are normalized against their own face outer loop before closure, adjacency and integration so winding direction does not change the result. Face orientation is made consistent across shared edges within each connected component; a shell whose orientation conflicts is rejected. Independent solids each contribute their absolute volume even when oppositely wound, while a genuinely nested cavity subtracts from its container; nesting is decided by the signed solid angle subtended by each shell at a point on another shell surface, which stays correct when a coplanar face is split into extra triangles. A truncated shell or one with capped openings contributes no volume. The result is scaled by the accumulated transform and converted to volume_unit; open shells contribute zero',
        'component_instances' => 'count of component instance leaves in scope',
        'inheritance' => 'source is direct when set on the measured entity, inherited when taken from a container ancestor, unassigned when neither is set, and mixed when a row has both direct and inherited contributions; tag_sources and material_sources list every source seen',
        'instance_transform' => 'measurements use the full accumulated parent-to-entity 3x3 transform, including component instances and groups; lengths, areas and volumes use direction-specific scaling, and mirrored geometry counts positively',
        'openings' => 'inner loops whose area is at or above min_opening_area (in area_unit squared) are deducted from face area; opening loops are bounded while enumerating, and a face whose openings were capped contributes no area and its container no volume; through-holes in a closed shell are deducted by the signed-tetrahedron shell formula, which counts every loop of every face',
        'traversal' => 'traversal stops at entity, depth, shell, loop, opening and row limits; the entity limit bounds actual enumeration of roots, children and placement instances before the work is done, not just visited entities, and each resolved instance path is paid once by its placement so occurrences near the cap are not discarded; stop_reasons lists every limit actually hit; a truncated shell or one with unresolved face orientation contributes no volume; a deadline expiry raises instead of returning partial results, and selected descendants of a selected container are visited once; contributors_truncated marks rows whose contributor list was capped',
        'scope' => 'selection_ids limits traversal to the given entities and keeps their inherited tag/material and instance path; a definition child is resolved through every placing instance up to the model root, so nested instance transforms and tags are preserved; selecting a container and a descendant measures each full instance path once; otherwise the whole model root is traversed'
      }.freeze
      ADAPTER_VERSION = '0.4.1' # x-release-please-version
      OPTION_KEY_PATTERN = /\A[a-z][a-z0-9_]{0,63}\z/.freeze
      PROBE_ENTRY_PATTERN = /\A[A-Z][A-Za-z0-9]*(?:::[A-Z][A-Za-z0-9]*)*[#.][A-Za-z_][A-Za-z0-9_]*[?!=]?\z/.freeze
      IMPORT_EXTENSIONS = %w[.3ds .dae .dwg .dxf .ifc .kmz .obj .skp .stl].freeze
      EXPORT_EXTENSIONS = %w[.3ds .dae .dwg .dxf .fbx .glb .ifc .kmz .obj .pdf .usdz .wrl .xsi].freeze
      UNIT_FACTORS = {
        'inches' => 1.0,
        'feet' => 12.0,
        'millimeters' => 1.0 / 25.4,
        'centimeters' => 1.0 / 2.54,
        'meters' => 1.0 / 0.0254
      }.freeze

      def initialize
        @commands = {
          'diagnostics.ping' => method(:ping),
          'diagnostics.api_probe' => method(:api_probe),
          'model.inspect' => method(:inspect_model),
          'model.list_entities' => method(:list_entities),
          'model.quantity_takeoff' => method(:quantity_takeoff),
          'model.save' => method(:save_model),
          'model.save_copy' => method(:save_copy),
          'model.validate' => method(:validate_model),
          'model.import' => method(:import_model),
          'model.export' => method(:export_model),
          'geometry.add_box' => method(:add_box),
          'geometry.add_cylinder' => method(:add_cylinder),
          'geometry.group' => method(:group_entities),
          'entity.transform' => method(:transform_entity),
          'entity.rename' => method(:rename_entity),
          'entity.erase' => method(:erase_entities),
          'entity.select' => method(:select_entities),
          'materials.list' => method(:list_materials),
          'materials.create' => method(:create_material),
          'materials.update' => method(:update_material),
          'materials.assign' => method(:assign_material),
          'materials.remove' => method(:remove_material),
          'scenes.list' => method(:list_scenes),
          'scenes.create' => method(:create_scene),
          'scenes.update' => method(:update_scene),
          'scenes.remove' => method(:remove_scene),
          'tags.list' => method(:list_tags),
          'tags.create' => method(:create_tag),
          'tags.assign' => method(:assign_tag),
          'tags.remove' => method(:remove_tag)
        }.freeze
      end

      def execute(command_name, params)
        command = @commands[command_name]
        raise ArgumentError, "Unsupported SketchUp command: #{command_name}" unless command

        values = params.dup
        deadline = values.delete('_dcc_mcp_deadline_unix_ms')
        if deadline && integer(deadline, 'deadline') <= (Time.now.to_f * 1000).to_i
          raise 'SketchUp request expired before main-thread execution'
        end
        @takeoff_deadline = deadline
        command.call(values)
      end

      private

      def ping(params)
        require_keys(params, [])
        {
          'status' => 'ok',
          'sketchup_version' => Sketchup.version.to_s,
          'ruby_version' => RUBY_VERSION.to_s,
          'host_pid' => Process.pid,
          'adapter_version' => ADAPTER_VERSION,
          'plugin_path' => File.expand_path(__dir__),
          'host_thread_id' => Thread.current.object_id,
          'command_count' => @commands.length,
          'model_valid' => model.valid?
        }
      end

      # Answer "does this host expose the API the adapter depends on?" without
      # the Ruby side owning a second copy of the list. The caller (the Python
      # doctor) reads the symbols out of compat_matrix.json and sends them, so
      # the matrix stays the single source of truth across both runtimes.
      def api_probe(params)
        require_keys(params, %w[symbols], %w[symbols])
        symbols = params['symbols']
        raise ArgumentError, 'symbols must be an array' unless symbols.is_a?(Array)
        raise ArgumentError, "symbols must contain at most #{MAX_PROBE_SYMBOLS} entries" if symbols.length > MAX_PROBE_SYMBOLS

        {
          'status' => 'ok',
          'sketchup_version' => Sketchup.version.to_s,
          'ruby_version' => RUBY_VERSION.to_s,
          'probe' => symbols.map { |entry| probe_entry(entry) }
        }
      end

      def inspect_model(params)
        require_keys(params, [])
        entities = model.entities.to_a
        type_counts = entities.each_with_object(Hash.new(0)) do |entity, counts|
          counts[entity.typename.to_s] += 1
        end
        {
          'title' => model.title.to_s,
          'name' => model.name.to_s,
          'path' => model.path.to_s,
          'guid' => model.guid.to_s,
          'modified' => model.modified?,
          'valid' => model.valid?,
          'root_entity_count' => entities.length,
          'root_entity_types' => type_counts.sort.to_h,
          'material_count' => model.materials.length,
          'scene_count' => model.pages.length,
          'tag_count' => model.layers.length,
          'selection_count' => model.selection.length,
          'active_edit_depth' => Array(model.active_path).length,
          'bounds' => bounds_summary(model.bounds)
        }
      end

      def list_entities(params)
        require_keys(params, %w[kind limit])
        kind = optional_string(params['kind'])
        limit = params.key?('limit') ? integer(params['limit'], 'limit', 1, MAX_LIST_ITEMS) : 200
        values = model.entities.to_a
        values.select! { |entity| entity.typename.to_s.casecmp?(kind) } if kind
        {
          'entities' => values.first(limit).map { |entity| entity_summary(entity) },
          'total' => values.length,
          'truncated' => values.length > limit,
          'scope' => 'root'
        }
      end

      # Read-only quantity takeoff. Walks the selected scope once and groups
      # each drawable (face or edge) by the tag and material it inherits from
      # itself or its nearest container ancestor. Nothing is written and no
      # operation is opened, so repeated calls on an unchanged model return the
      # same numbers.
      #
      # Counting rules are versioned in TAKEOFF_RULE_VERSION and echoed in every
      # result together with the formulas, so a caller can trace a row back to
      # the exact rule that produced it.
      def quantity_takeoff(params)
        require_keys(
          params, %w[selection_ids group_by unit min_area min_opening_area filters]
        )
        selection = takeoff_scope(params)
        group_by = takeoff_group_by(params)
        unit = unit_name(params.fetch('unit', 'meters'))
        min_area = params.key?('min_area') ? number(params['min_area'], 'min_area', 0.0) : 0.0
        min_opening_area = if params.key?('min_opening_area')
                             number(params['min_opening_area'], 'min_opening_area', 0.0)
                           else
                             0.0
                           end
        filters = takeoff_filters(params['filters'])
        deadline = @takeoff_deadline

        rows_by_key = {}
        visited = 0
        # One budget shared by root/path resolution, the traversal stack and
        # every child/instance collection. Its stop_reasons are the run's single
        # source of truth for truncation.
        budget = TakeoffBudget.new(MAX_TAKEOFF_IDS)
        stop_reasons = budget.stop_reasons
        # An explicit stack keeps deep hierarchies off the Ruby call stack.
        # Each frame carries the inherited tag/material, the full accumulated
        # 3x3 transform and the instance path from model space to the entity.
        # Resolving a selected definition child through every placing instance
        # preserves each occurrence's scale and tag; distinct instances stay
        # independent while a child under a selected container is visited once.
        # Resolve roots and instance paths under the same shared budget that
        # bounds the traversal, so a huge selection or heavily placed definition
        # cannot be copied in full before the cap is applied.
        paths = []
        takeoff_bounded_enum(selection || model.entities, budget) do |item|
          takeoff_check_deadline!
          # Each root draws once from the shared budget; resolved instance
          # paths are paid for by their placement expansions, so charging them
          # here again nearly emptied the cap for heavily placed definitions.
          next unless budget.consume

          takeoff_instance_paths(item, budget).each { |path| paths << path }
        end
        # An entity reached through its placing instance and the instance
        # itself resolve to the same path: dedup by full path key. Every
        # explicitly resolved path stays in the stack, including a child whose
        # ancestor was also selected. Duplicate measurement is prevented later,
        # when traversal would reach the same full path: dropping it here would
        # lose the child entirely if the ancestor's child enumeration is cut off
        # by the shared budget before it gets there.
        seen_paths = {}
        stack = []
        paths.each do |path|
          key = takeoff_path_key(path)
          next if seen_paths[key]

          seen_paths[key] = true
          inherited = takeoff_inherited(path)
          stack << [path.first, inherited['tag'], inherited['material'],
                    takeoff_start_matrix(path), 0, path]
        end
        stack.reverse!

        until stack.empty?
          item, tag, material, matrix, depth, path = stack.pop
          takeoff_check_deadline!
          next unless item.respond_to?(:valid?) && item.valid?
          # Every stack frame was admitted by a budgeted enumeration above
          # (a root, an instance or a child), so no extra consume is needed
          # here: counting again would halve the cap for ordinary models.
          visited += 1

          own_tag = takeoff_tag(item)
          own_material = takeoff_material(item)
          # The default layer means "not explicitly tagged": a container tag
          # wins over it, and it is only reported when no container has one.
          # Keep the inherited context separate from the displayed tag: the
          # default fallback is a grouping label, not something a child should
          # later report as an inherited tag. Otherwise the same face reads
          # "inherited" when reached through a default-tagged container and
          # "unassigned" when selected on its own.
          inherited_tag = tag
          inherited_material = material
          default_tag = takeoff_default_tag(model)
          explicit_tag = own_tag && own_tag != default_tag ? own_tag : nil
          effective_tag = explicit_tag || inherited_tag
          effective_material = own_material || inherited_material
          tag_source = if explicit_tag
                         'direct'
                       elsif inherited_tag
                         'inherited'
                       else
                         'unassigned'
                       end
          tag = effective_tag || default_tag
          material_source = if own_material
                              'direct'
                            elsif inherited_material
                              'inherited'
                            else
                              'unassigned'
                            end
          material = effective_material
          if !filters || takeoff_matches_filter?(tag, material, filters)
            takeoff_contribute(
              rows_by_key, item, tag, material, tag_source, material_source,
              group_by, unit, min_area, min_opening_area, matrix, stop_reasons, path
            )
          end
          takeoff_check_deadline!

          if depth >= MAX_TAKEOFF_DEPTH
            takeoff_stop(stop_reasons, 'max_depth') unless takeoff_children(item).nil?
            next
          end
          children = takeoff_children(item)
          next if children.nil?
          child_matrix = takeoff_compose_matrix(matrix, item)
          child_path = ([item] + (path || [])).uniq
          pending = []
          # A child already resolved as an explicit selection root is covered:
          # skip it before the budget guard, or an already-covered child could
          # spend the final unit and make an uncovered sibling look truncated.
          covered = lambda { |child| seen_paths[takeoff_path_key([child] + child_path)] }
          takeoff_bounded_enum(children, budget, covered) do |child|
            next unless budget.consume

            pending << child
          end
          pending.reverse_each do |child|
            # Pass the parent's effective tag/material (its own explicit tag
            # or what it inherited) as the child's context. The default label
            # used for display is not meaningful context, so a default-tagged
            # container does not turn into an "inherited" tag on its children.
            stack << [child, effective_tag, effective_material, child_matrix,
                      depth + 1, [child] + child_path]
          end
        end

        takeoff_check_deadline!
        rows = rows_by_key.values.sort_by { |row| [row['tag'].to_s, row['material'].to_s] }
        if rows.length > MAX_TAKEOFF_GROUPS
          rows = rows.first(MAX_TAKEOFF_GROUPS)
          stop_reasons << 'max_rows' unless stop_reasons.include?('max_rows')
        end
        takeoff_finish_sources(rows)
        symbol = TAKEOFF_UNIT_SYMBOLS.fetch(unit)
        {
          'rule_version' => TAKEOFF_RULE_VERSION,
          'unit' => unit,
          'area_unit' => "#{symbol}2",
          'volume_unit' => "#{symbol}3",
          'length_unit' => symbol,
          'angle_unit' => 'degrees',
          'group_by' => group_by,
          'scope' => selection ? 'selection' : 'model',
          'rows' => rows,
          'row_count' => rows.length,
          'entity_count' => visited,
          'truncated' => !stop_reasons.empty?,
          'stop_reasons' => stop_reasons,
          'min_opening_area' => min_opening_area,
          'opening_unit' => "#{symbol}2",
          'calculation' => TAKEOFF_CALCULATION,
          'limits' => {
            'max_entities' => MAX_TAKEOFF_IDS,
            'max_rows' => MAX_TAKEOFF_GROUPS,
            'max_contributors' => MAX_TAKEOFF_CONTRIBUTORS,
            'max_depth' => MAX_TAKEOFF_DEPTH,
            'max_shell_faces' => MAX_TAKEOFF_SHELL_FACES,
            'max_openings' => MAX_TAKEOFF_OPENINGS,
            'max_loop_vertices' => MAX_TAKEOFF_LOOP_VERTICES
          }
        }
      end

      # Deadline set by execute() just before this command runs. Traversal,
      # geometry and result assembly check it so a large model fails loudly
      # rather than timing out at the bridge with a partial answer. The clock
      # is a method so regression tests can drive it deterministically.
      def takeoff_now_ms
        (Time.now.to_f * 1000).to_i
      end

      def takeoff_check_deadline!
        deadline = @takeoff_deadline
        return unless deadline && takeoff_now_ms >= deadline

        raise 'SketchUp quantity takeoff exceeded its deadline'
      end

      def takeoff_stop(reasons, reason)
        reasons << reason unless reasons.include?(reason)
      end

      # Nearest meaningful tag/material from a container chain, ordered from
      # the entity's immediate parent outwards. A chain entry is a container
      # whose direct tag/material is inherited by the selected leaf.
      def takeoff_inherited(chain)
        ancestors = chain.drop(1)
        default_tag = takeoff_default_tag(model)
        tag = ancestors.map { |item| takeoff_tag(item) }
                       .find { |value| value && value != default_tag }
        material = ancestors.map { |item| takeoff_material(item) }.compact.first
        { 'tag' => tag, 'material' => material }
      end

      # Stable identity for de-duplicating selection roots and their ancestors.
      def takeoff_entity_key(entity)
        entity.respond_to?(:persistent_id) ? entity.persistent_id : entity.object_id
      end

      # Resolve the placing paths for a selected entity. SketchUp reports the
      # active instance path via Model#active_path, but an explicit selection
      # may be deeper than the last edited context. An entity whose parent is a
      # component definition needs the instance(s) that place it: every
      # occurrence is measured with its own accumulated scale and tag, while
      # selecting the instance and that face yields one occurrence.
      #
      # A path runs from the measured entity outwards through its containers
      # and placing instances, ending at a model-root entity. Definitions have
      # no transform of their own, so each definition frame is replaced by the
      # instances that place it, repeatedly until no definition frames remain;
      # the definition is kept beside its instance for tag/material inheritance.
      def takeoff_instance_paths(entity, budget)
        takeoff_check_deadline!
        takeoff_expand_path([entity] + takeoff_parent_path(entity, budget), budget, 0)
      end

      # Walk outward from a selected entity to the model root. A definition
      # frame is replaced by each instance that places it (kept beside the
      # definition so its tag/material still inherit), then the instance's
      # own parent chain is appended so definitions nested inside other
      # definitions reach their outer placements too. Every placement comes
      # from the shared budget, so branches cannot each spend a fresh cap and
      # a product of placements cannot be copied past the total limit.
      def takeoff_expand_path(path, budget, depth)
        index = path.each_index.find do |position|
          takeoff_definition?(path[position]) && !takeoff_placed_by?(path, position)
        end
        # No definition frame left to resolve: this path reaches the model
        # root with its full transform and tag context and is complete.
        return [path] if index.nil?

        # An unresolved definition past the expansion depth cannot be measured
        # correctly (its placing instance's scale and tag would be missing).
        # Drop the path and flag the depth truncation rather than report a
        # wrong value as complete.
        if depth >= MAX_TAKEOFF_DEPTH
          budget.stop('max_depth')
          return []
        end

        definition = path[index]
        placements = []
        complete = takeoff_bounded_enum(definition.instances, budget) do |instance|
          # Each placement is a host item drawn from the shared budget. Without
          # consuming here, a definition with thousands of instances would be
          # fully copied into `placements` before the cap is ever applied.
          next unless budget.consume

          takeoff_check_deadline!
          placements << instance
        end
        # Keep every placement admitted before the cap: each one resolves to a
        # complete path, so dropping them would discard measurable occurrences
        # only because a later sibling did not fit. The cutoff is already
        # recorded by budget.stop('max_entities'). Only when no placement could
        # be admitted at all is the branch unresolvable: a genuinely empty
        # definition stays as-is, while one cut off before its first placement
        # is dropped. Deeper expansion applies the same rule recursively, so
        # branches missing an outer context are still discarded.
        return complete ? [path] : [] if placements.empty?

        expanded = []
        placements.each do |instance|
          outer = takeoff_parent_path(instance, budget)
          grown = path[0...index] + [instance, definition] + outer + path[(index + 1)..-1]
          takeoff_expand_path(grown, budget, depth + 1).each do |resolved|
            expanded << resolved
          end
        end
        expanded
      end

      # A definition is a container that is placed through instances rather
      # than being directly visible in model space.
      def takeoff_definition?(entity)
        entity.respond_to?(:instances) && entity.respond_to?(:entities)
      end

      # True when the frame just inside a definition is the instance that
      # places it, so that definition has already been expanded in this path.
      def takeoff_placed_by?(path, index)
        return false if index.zero?

        previous = path[index - 1]
        previous.respond_to?(:definition) && previous.definition &&
          takeoff_entity_key(previous.definition) == takeoff_entity_key(path[index])
      end

      # Enumerate a collection under the shared budget, stopping as soon as the
      # budget is spent so a deep tree of individually small collections cannot
      # visit far more items than the cap. Each call site charges its own items
      # with budget.consume; this guard ensures no further host item is pulled
      # after the cap is hit and records 'max_entities' at that point. Returns
      # false when the enumeration was cut short by the cap, so callers can
      # discard incomplete results instead of treating them as complete.
      def takeoff_bounded_enum(collection, budget, skip = nil)
        return true unless collection.respond_to?(:each)

        complete = true
        collection.each do |item|
          # A caller may skip items already admitted through another path.
          # Such items draw nothing from the cap, so check them before the
          # guard: otherwise an already-covered item could consume the final
          # unit that a genuinely new sibling still needs.
          next if skip && skip.call(item)

          if budget.exhausted?
            budget.stop('max_entities')
            complete = false
            break
          end
          yield item
        end
        complete
      end

      # Walk parent links from an entity's immediate parent outwards. The walk
      # is capped at the depth limit; a definition chain that cannot be fully
      # resolved within that many frames is discarded by takeoff_expand_path
      # with a max_depth stop reason rather than measured incompletely.
      def takeoff_parent_path(entity, _budget)
        path = []
        seen = {}
        current = entity
        while current.respond_to?(:parent) && (parent = current.parent) && !seen[takeoff_entity_key(parent)]
          break if path.length >= MAX_TAKEOFF_DEPTH

          seen[takeoff_entity_key(parent)] = true
          path << parent
          current = parent
        end
        path
      end

      # Identity of an instance path. A definition child reached through two
      # different instances has two distinct path keys. A resolved path keeps
      # the definition beside its placing instance, while a traversal path
      # carries only the instance; drop that definition frame so the two forms
      # of the same full path compare equal and de-duplicate correctly.
      def takeoff_path_key(path)
        path.each_with_index.reject do |entity, index|
          index.positive? && takeoff_placed_by?(path, index) && takeoff_definition?(entity)
        end.map { |entity, _index| takeoff_entity_key(entity) }
      end

      # Accumulated transform for a selected entity: compose the transforms of
      # its ancestors from the outermost inwards. The entity's own transform,
      # when it has one, is applied by takeoff_compose_matrix when its children
      # and its own shell are measured.
      def takeoff_start_matrix(path)
        matrix = takeoff_identity
        path.drop(1).reverse_each do |ancestor|
          # Definitions have no transformation of their own; their placing
          # instance (already in the path) supplies it.
          next if takeoff_definition?(ancestor)

          matrix = takeoff_compose_matrix(matrix, ancestor)
        end
        matrix
      end

      # SketchUp places unmarked geometry on the default layer, so that name is
      # the fallback group for a leaf with no explicit or inherited tag.
      def takeoff_default_tag(current_model)
        default = current_model.layers[0] if current_model.respond_to?(:layers)
        name = default.respond_to?(:name) ? default.name.to_s : ''
        name.empty? ? nil : name
      end

      def takeoff_finish_sources(rows)
        rows.each do |row|
          { 'tag_source' => 'tag_sources', 'material_source' => 'material_sources' }.each do |field, plural|
            values = row.delete(plural) || []
            row[field] = values.length > 1 ? 'mixed' : (values.first || 'unassigned')
            row[plural] = values.uniq
          end
          ids = row.delete('_entity_ids') || {}
          row['contributors_truncated'] = ids.length > row['contributors'].length
        end
      end

      def takeoff_scope(params)
        return nil unless params.key?('selection_ids') && !params['selection_ids'].nil?

        values = params['selection_ids']
        raise ArgumentError, 'selection_ids must be an array' unless values.is_a?(Array)
        unless values.length.between?(1, MAX_TAKEOFF_IDS)
          raise ArgumentError, "selection_ids must contain 1 to #{MAX_TAKEOFF_IDS} values"
        end

        entities(values)
      end

      # Optional narrowing by tag/material name. A filter is an object with
      # `tag` and/or `material` arrays; a contribution is kept when at least
      # one requested tag (if any) and one requested material (if any) match.
      # Filtering narrows only contributions, not traversal, so descendants of
      # a filtered container are still visited.
      def takeoff_filters(value)
        return nil if value.nil?

        raise ArgumentError, 'filters must be an object' unless value.is_a?(Hash)
        tags = takeoff_filter_names(value['tag'], 'filters.tag')
        materials = takeoff_filter_names(value['material'], 'filters.material')
        raise ArgumentError, 'filters must contain tag or material' if tags.nil? && materials.nil?

        { 'tag' => tags, 'material' => materials }
      end

      def takeoff_filter_names(value, name)
        return nil if value.nil?
        raise ArgumentError, "#{name} must be an array" unless value.is_a?(Array)
        unless value.length.between?(1, MAX_TAKEOFF_IDS)
          raise ArgumentError, "#{name} must contain 1 to #{MAX_TAKEOFF_IDS} values"
        end
        value.each { |item| non_empty_string(item, name) }
      end

      def takeoff_matches_filter?(tag, material, filters)
        if filters['tag'] && !filters['tag'].include?(tag)
          return false
        end
        if filters['material'] && !filters['material'].include?(material)
          return false
        end
        true
      end

      def takeoff_group_by(params)
        value = params.fetch('group_by', 'tag')
        case value
        when 'tag' then ['tag']
        when 'material' then ['material']
        when 'tag+material' then TAKEOFF_GROUP_KEYS
        else raise ArgumentError, 'group_by must be tag, material, or tag+material'
        end
      end

      def takeoff_tag(entity)
        return nil unless entity.respond_to?(:layer) && entity.layer

        name = entity.layer.name.to_s
        name.empty? ? nil : name
      end

      def takeoff_material(entity)
        return nil unless entity.respond_to?(:material)

        material = entity.material
        return nil unless material

        name = (material.respond_to?(:display_name) ? material.display_name : material.name).to_s
        name.empty? ? nil : name
      end

      # Measure drawables in the full accumulated 3D transform of their scope.
      # Faces and edges are visited directly; a group or component instance is
      # additionally measured once through the closed shell of its own
      # entities/definition (signed-tetrahedron volume), with every loop point
      # transformed first. Because scaling happens on the geometry itself,
      # non-uniform scales and rotations are measured correctly without any
      # single scalar factor.
      def takeoff_contribute(rows_by_key, entity, tag, material, tag_source, material_source,
                             group_by, unit, min_area, min_opening_area, matrix, stop_reasons, path)
        # UNIT_FACTORS converts input units -> inches; takeoff reports the
        # reverse direction, so divide native inches by the factor.
        factor = 1.0 / UNIT_FACTORS.fetch(unit)
        effective = takeoff_compose_matrix(matrix, entity)
        if entity.is_a?(Sketchup::Face)
          loops = takeoff_face_loops(entity, effective)
          # A capped loop or an unbounded set of openings cannot be measured
          # accurately. Mark the result truncated and skip the affected area,
          # so no shrunken number is silently reported as complete.
          takeoff_stop(stop_reasons, loops[:capped_reason]) if loops[:capped]
          area_native = if loops[:capped]
                          0.0
                        elsif loops[:outer].empty?
                          entity.area.to_f
                        else
                          takeoff_effective_area(
                            loops[:outer], loops[:inner], factor, min_opening_area, stop_reasons
                          )
                        end
          area = area_native * factor * factor
          return if area < min_area
          takeoff_row(rows_by_key, tag, material, tag_source, material_source, group_by, entity) do |row|
            row['face_area'] += area
            row['face_count'] += 1
          end
        elsif entity.is_a?(Sketchup::Edge)
          length = entity.length.to_f * takeoff_edge_scale(effective, entity)
          takeoff_row(rows_by_key, tag, material, tag_source, material_source, group_by, entity) do |row|
            row['edge_length'] += length * factor
          end
        elsif entity.is_a?(Sketchup::ComponentInstance)
          takeoff_row(rows_by_key, tag, material, tag_source, material_source, group_by, entity) do |row|
            row['component_instances'] += 1
          end
        end
        shell = if entity.is_a?(Sketchup::ComponentInstance)
                  entity.respond_to?(:definition) ? entity.definition&.entities : nil
                elsif drawable?(entity)
                  nil
                else
                  takeoff_shell(entity)
                end
        return unless shell

        # Enumerate with a bound so an unbounded shell cannot be fully
        # materialised before the face cap is applied. A shell that exceeds
        # any limit cannot be proven complete, so its prefix is never treated
        # as a closed solid: skip volume entirely while keeping other measures.
        faces = []
        shell_size = 0
        shell.each do |face|
          shell_size += 1
          faces << face if faces.length < MAX_TAKEOFF_SHELL_FACES
          break if shell_size > MAX_TAKEOFF_SHELL_FACES
        end
        if shell_size > faces.length
          takeoff_stop(stop_reasons, 'max_shell_faces')
          return
        end
        shell_capped = false
        shell_cap_reason = nil
        transformed = faces.map do |face|
          loops = takeoff_face_loops(face, effective)
          shell_capped ||= loops[:capped]
          shell_cap_reason ||= loops[:capped_reason]
          [loops[:outer], loops[:inner]]
        end
        if shell_capped
          takeoff_stop(stop_reasons, shell_cap_reason || 'max_loop_vertices')
          return
        end

        volume = takeoff_shell_volume(transformed, factor, stop_reasons)
        return unless volume && volume > 0.0
        takeoff_row(rows_by_key, tag, material, tag_source, material_source, group_by, entity) do |row|
          row['solid_volume'] += volume
        end
      end

      def drawable?(entity)
        entity.is_a?(Sketchup::Face) || entity.is_a?(Sketchup::Edge)
      end

      def takeoff_children(entity)
        if entity.is_a?(Sketchup::ComponentInstance)
          definition = entity.respond_to?(:definition) ? entity.definition : nil
          definition&.entities
        elsif entity.respond_to?(:entities)
          entity.entities
        end
      end

      # A container's own faces form its shell. Definitions of component
      # instances are reached through takeoff_children, not here, so the same
      # volume is not attributed twice.
      def takeoff_shell(entity)
        return nil if entity.is_a?(Sketchup::ComponentInstance)
        return nil unless entity.respond_to?(:entities)

        entity.entities
      end

      def takeoff_row(rows_by_key, tag, material, tag_source, material_source, group_by, entity)
        key = group_by.map { |dimension| dimension == 'tag' ? tag : material }
        row = rows_by_key[key]
        unless row
          row = {
            'tag' => group_by.include?('tag') ? tag : nil,
            'material' => group_by.include?('material') ? material : nil,
            'tag_source' => nil,
            'material_source' => nil,
            'tag_sources' => [],
            'material_sources' => [],
            'face_area' => 0.0,
            'face_count' => 0,
            'edge_length' => 0.0,
            'solid_volume' => 0.0,
            'component_instances' => 0,
            'entity_count' => 0,
            'contributors' => [],
            '_entity_ids' => {}
          }
          rows_by_key[key] = row
        end
        if group_by.include?('tag') && !row['tag_sources'].include?(tag_source)
          row['tag_sources'] << tag_source
        end
        if group_by.include?('material') && !row['material_sources'].include?(material_source)
          row['material_sources'] << material_source
        end
        entity_id = persistent_id(entity)
        first_contribution = !row['_entity_ids'].key?(entity_id)
        row['_entity_ids'][entity_id] = true
        if first_contribution
          row['entity_count'] += 1
          if row['contributors'].length < MAX_TAKEOFF_CONTRIBUTORS
            row['contributors'] << {
              'persistent_id' => entity_id,
              'type' => entity.typename.to_s
            }
          end
        end
        yield row
      end

      # A 3x3 linear transform is stored as three row vectors. Applying it to
      # geometry rather than collapsing it to three scalar factors is what makes
      # non-uniform instance/group scales measure correctly.
      def takeoff_identity
        [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]]
      end

      def takeoff_matrix(entity)
        transformation = entity.respond_to?(:transformation) ? entity.transformation : nil
        return nil unless transformation

        xaxis = transformation.respond_to?(:xaxis) ? transformation.xaxis : nil
        yaxis = transformation.respond_to?(:yaxis) ? transformation.yaxis : nil
        zaxis = transformation.respond_to?(:zaxis) ? transformation.zaxis : nil
        return nil unless xaxis && yaxis && zaxis

        columns = [xaxis, yaxis, zaxis].map do |axis|
          [axis.x.to_f, axis.y.to_f, axis.z.to_f]
        end
        (0..2).map { |row| columns.map { |column| column[row] } }
      rescue StandardError
        nil
      end

      def takeoff_compose_matrix(parent, entity)
        local = takeoff_matrix(entity)
        return parent unless local

        (0..2).map do |row|
          (0..2).map do |column|
            (0..2).sum { |index| parent[row][index] * local[index][column] }
          end
        end
      end

      def takeoff_apply_matrix(matrix, point)
        vector = [point.x.to_f, point.y.to_f, point.z.to_f]
        (0..2).map { |row| (0..2).sum { |column| matrix[row][column] * vector[column] } }
      end

      # Edges with explicit endpoints are scaled along their real direction;
      # otherwise the largest axis scale is a deterministic, conservative
      # length bound (the API does not expose a direction to be more precise).
      def takeoff_edge_scale(matrix, entity)
        ends = if entity.respond_to?(:start) && entity.respond_to?(:end)
                 [takeoff_endpoint(entity.start), takeoff_endpoint(entity.end)]
               elsif entity.respond_to?(:vertices) && entity.vertices.length >= 2
                 [takeoff_endpoint(entity.vertices.first), takeoff_endpoint(entity.vertices.last)]
               end
        if ends && ends.all? { |point| point.respond_to?(:x) }
          first = takeoff_apply_matrix(matrix, ends[0])
          last = takeoff_apply_matrix(matrix, ends[1])
          delta = (0..2).map { |index| last[index] - first[index] }
          magnitude = Math.sqrt(delta.sum { |component| component * component })
          a = %i[x y z].map { |axis| ends[0].send(axis).to_f }
          b = %i[x y z].map { |axis| ends[1].send(axis).to_f }
          original = Math.sqrt((0..2).sum { |index| (b[index] - a[index])**2 })
          return magnitude / original if original > 0.0
        end
        axis_lengths = (0..2).map { |axis| Math.sqrt((0..2).sum { |row| matrix[row][axis]**2 }) }
        # Without endpoint direction a single scale must be chosen. A uniform
        # transform makes the choice exact; otherwise use the largest axis as a
        # deterministic bound rather than an arbitrary geometric mean.
        return axis_lengths.first if axis_lengths.uniq.length <= 1

        axis_lengths.max
      end

      # SketchUp's Edge#start/#end return Sketchup::Vertex, whose coordinates
      # live on #position; older fakes return a Point3d directly.
      def takeoff_endpoint(value)
        value.respond_to?(:position) ? value.position : value
      end

      # Outer area minus qualifying openings, all in transformed square inches.
      def takeoff_effective_area(outer_points, loops, factor, min_opening_area, stop_reasons)
        openings = takeoff_openings(loops, factor, min_opening_area, stop_reasons)
        takeoff_polygon_area(outer_points) - openings.sum { |opening| opening[:area] }
      end

      def takeoff_openings(loops, factor, min_opening_area, stop_reasons)
        return [] if loops.nil? || loops.empty?

        if loops.length > MAX_TAKEOFF_OPENINGS
          takeoff_stop(stop_reasons, 'max_openings')
          loops = loops.first(MAX_TAKEOFF_OPENINGS)
        end
        loops.map do |points|
          next if points.length < 3

          native_area = takeoff_polygon_area(points)
          next if native_area * factor * factor < min_opening_area

          { points: points, area: native_area }
        end.compact
      end

      # Newell's method: the true area of a 3D polygon regardless of its plane.
      # A shoelace in XY alone reports zero for vertical walls.
      def takeoff_polygon_area(points)
        return 0.0 if points.length < 3

        normal = [0.0, 0.0, 0.0]
        points.each_with_index do |point, index|
          other = points[(index + 1) % points.length]
          a = Array(point)
          b = Array(other)
          normal[0] += (a[1] - b[1]) * (a[2] + b[2])
          normal[1] += (a[2] - b[2]) * (a[0] + b[0])
          normal[2] += (a[0] - b[0]) * (a[1] + b[1])
        end
        Math.sqrt(normal.sum { |component| component * component }) / 2.0
      end

      # Volume of a closed shell by the divergence theorem. Every loop of every
      # face participates through its tetrahedron fan. The signed fan of a
      # single face only has meaning relative to its neighbours: a shell whose
      # faces are not consistently wound (for example one face reversed) makes
      # their contributions cancel incorrectly. We therefore first derive a
      # consistent orientation across every shared edge; if the host's winding
      # cannot be resolved into one, volume is rejected instead of reported.
      #
      # Inner loops are oriented against their own face's outer loop by Newell
      # normal, so a hole is subtracted regardless of how the host winds it.
      # A shell is closed when every undirected loop edge is shared by exactly
      # two faces. `faces` is [outer_points, inner_loops] pairs already mapped
      # into the scope's transformed coordinate space.
      def takeoff_shell_volume(faces, factor, stop_reasons)
        faces = faces.select { |outer, _inner| outer.length >= 3 }
        return nil if faces.empty?
        # Orient every inner loop against its own face's outer loop once, up
        # front. Adjacency, closure and the tetrahedron fan must all see the
        # same winding: deriving closure from the host's raw loops while
        # reversing inner loops only during integration let two inputs that
        # describe the identical solid produce 12 in3 or 0 in3.
        faces = faces.map do |outer, inner_loops|
          normal = takeoff_loop_normal(outer)
          [outer, inner_loops.map do |points|
            next points if points.length < 3

            inner_normal = takeoff_loop_normal(points)
            aligned = (0..2).sum { |axis| normal[axis] * inner_normal[axis] } >= 0.0
            # A shell's opening is bounded by an inner loop wound against its
            # own face. Reversing a wrongly wound loop makes closure, adjacency
            # and integration agree on one winding for the same geometry.
            aligned ? points.reverse : points
          end]
        end
        return nil unless takeoff_closed_shell?(faces)

        # Adjacency across shared edges. On a consistently wound surface two
        # neighbouring faces traverse their shared edge in opposite directions;
        # when they traverse it the same way, one of them is reversed.
        edge_owners = Hash.new { |hash, key| hash[key] = [] }
        faces.each_with_index do |(outer, inner_loops), index|
          ([outer] + inner_loops).each do |points|
            next if points.length < 3

            points.each_with_index do |point, vertex|
              other = points[(vertex + 1) % points.length]
              edge = [point, other].sort
              edge_owners[edge] << [index, edge[0] == point]
            end
          end
        end
        adjacency = Array.new(faces.length) { [] }
        edge_owners.each_value do |owners|
          next unless owners.length == 2

          (first, first_forward) = owners[0]
          (second, second_forward) = owners[1]
          next if first == second

          # A closed shell shares each edge with exactly two faces. In a
          # consistently wound shell those two traverse the edge in opposite
          # directions (one forward, one backward); equal directions means one
          # face is wound against its neighbour and must be flipped.
          same_direction = first_forward == second_forward
          adjacency[first] << [second, same_direction]
          adjacency[second] << [first, same_direction]
        end

        # Base fan per face: the sign volume of its outer polygon minus the
        # sign volume of each opening, using the same normalized winding the
        # adjacency walk above relies on. The per-component sign applied below
        # then enforces a consistent global orientation.
        base = faces.each_with_index.map do |(outer, inner_loops), _index|
          takeoff_check_deadline!
          fan = takeoff_loop_volume(outer)
          inner_loops.each do |points|
            next if points.length < 3

            # Inner loops are now wound against the outer loop, so their
            # signed fan subtracts the opening from the face's contribution.
            fan += takeoff_loop_volume(points)
          end
          fan
        end

        # Propagate a consistent orientation across every connected component.
        # A face reached with two conflicting orientations is not orientable,
        # so the volume is rejected. Each component gets its own sign from its
        # signed fan sum: disjoint solids must both contribute positively even
        # when one was supplied with every face reversed. Nested components are
        # then signed by containment depth so a void subtracts from its solid.
        relative = Array.new(faces.length)
        visited = Array.new(faces.length, false)
        components = []
        faces.each_index do |start|
          next if visited[start]

          visited[start] = true
          relative[start] = false
          queue = [start]
          indices = []
          signed = 0.0
          until queue.empty?
            index = queue.shift
            takeoff_check_deadline!
            indices << index
            signed += relative[index] ? -base[index] : base[index]
            adjacency[index].each do |(neighbour, same_direction)|
              expected = same_direction ? !relative[index] : relative[index]
              return nil if visited[neighbour] && relative[neighbour] != expected
              next if visited[neighbour]

              visited[neighbour] = true
              relative[neighbour] = expected
              queue << neighbour
            end
          end
          components << {
            indices: indices, volume: signed.abs, signed: signed,
            flipped: indices.to_h { |index| [index, relative[index]] }
          }
        end

        # Containment depth decides the sign: a cavity inside a solid is at
        # depth 1 (subtract), an island inside that cavity at depth 2 (add),
        # and a disjoint solid at depth 0 (add). Winding never decides sign,
        # so two identical shells at the same centre always yield the same
        # volume whatever their relative orientation.
        containment = components.map do |component|
          components.map do |other|
            !other.equal?(component) && takeoff_shell_contains?(component, other, faces, other[:flipped])
          end
        end
        volume = components.each_with_index.sum do |component, index|
          depth = containment[index].count { |contained| contained }
          (depth.even? ? 1.0 : -1.0) * component[:volume]
        end
        volume.abs * factor * factor * factor
      end

      # Midpoints of every surface edge of a connected shell component. A ray
      # cast from such a point tests whether the component's surface lies
      # inside another closed shell, which differs from a centroid test when
      # two shells share a centre (concentric cubes).
      def takeoff_shell_edge_points(component, faces)
        points = []
        component[:indices].each do |index|
          outer, inner_loops = faces[index]
          ([outer] + inner_loops).each do |loop|
            next if loop.nil? || loop.length < 3

            loop.each_with_index do |vertex, position|
              other = loop[(position + 1) % loop.length]
              point = Array(vertex)
              neighbour = Array(other)
              next unless point.length >= 3 && neighbour.length >= 3
              next unless point.first.is_a?(Numeric) && neighbour.first.is_a?(Numeric)

              points << (0..2).map { |axis| (point[axis].to_f + neighbour[axis].to_f) / 2.0 }
            end
          end
        end
        points
      end

      # Axis-aligned bounds of a component's transformed surface points. Used
      # to reject impossible containment pairs before any geometry sampling.
      def takeoff_shell_bounds(component, faces)
        lower = [Float::INFINITY, Float::INFINITY, Float::INFINITY]
        upper = [-Float::INFINITY, -Float::INFINITY, -Float::INFINITY]
        component[:indices].each do |index|
          outer, inner_loops = faces[index]
          ([outer] + inner_loops).each do |loop|
            next if loop.nil?

            loop.each do |point|
              next unless point.is_a?(Array) && point.length >= 3

              (0..2).each do |axis|
                value = point[axis].to_f
                lower[axis] = value if value < lower[axis]
                upper[axis] = value if value > upper[axis]
              end
            end
          end
        end
        [lower, upper]
      end

      # True when the candidate's bounds fit inside the other shell's bounds.
      # A shell strictly inside another cannot have any surface point outside
      # the container's bounds (with a small tolerance for round-off), so a
      # bounds miss rules out containment without any solid-angle work.
      def takeoff_bounds_contained?(inner_bounds, outer_bounds)
        (0..2).all? do |axis|
          inner_bounds[0][axis] >= outer_bounds[0][axis] - 1e-9 &&
            inner_bounds[1][axis] <= outer_bounds[1][axis] + 1e-9
        end
      end

      # Containment test for nested closed components. A candidate lies inside
      # another shell when a point of its own surface is strictly inside that
      # shell. We measure this by the signed solid angle subtended by the
      # shell's oriented triangles at the point: it is +/-4*pi for a point
      # inside a closed oriented surface and 0 outside. Unlike an odd-parity
      # ray test, the solid angle is additive, so a ray passing exactly through
      # a shared edge or vertex (introduced by coplanar splits) cannot make two
      # adjacent triangles both count the crossing and flip the parity.
      #
      # A surface point is used instead of a centroid because two shells
      # sharing the same centre would otherwise report mutual containment.
      # The shell's triangles are oriented consistently with its volume by
      # takeoff_shell_volume, using the same adjacency walk.
      def takeoff_shell_contains?(component, other, faces, orientations)
        # Bounds prefilter: disjoint or partly-overlapping shells cannot be
        # nested, so skip the expensive per-triangle solid-angle sampling.
        # This bounds the main-thread cost when a definition places many
        # separate solids in the same scope.
        return false unless takeoff_bounds_contained?(
          takeoff_shell_bounds(component, faces), takeoff_shell_bounds(other, faces)
        )

        points = takeoff_shell_edge_points(component, faces)
        points.any? do |origin|
          takeoff_check_deadline!
          angle = 0.0
          other[:indices].each do |index|
            shell_outer, inner_loops = faces[index]
            flipped = orientations[index]
            ([shell_outer] + inner_loops).each do |loop|
              next if loop.length < 3

              (1...(loop.length - 1)).each do |vertex|
                triangle = [loop[0], loop[vertex], loop[vertex + 1]]
                triangle = triangle.reverse if flipped
                angle += takeoff_triangle_solid_angle(origin, *triangle)
              end
            end
          end
          angle.abs > 2.0 * Math::PI
        end
      end

      # Signed solid angle (steradians) subtended by an oriented triangle at a
      # point, via the atan2 formula. Its magnitude sums to 4*pi for an
      # enclosing oriented surface and cancels to zero outside, including for
      # points that lie exactly on a shared edge or vertex.
      def takeoff_triangle_solid_angle(point, a, b, c)
        av = (0..2).map { |axis| a[axis] - point[axis] }
        bv = (0..2).map { |axis| b[axis] - point[axis] }
        cv = (0..2).map { |axis| c[axis] - point[axis] }
        determinant =
          av[0] * (bv[1] * cv[2] - bv[2] * cv[1]) +
          av[1] * (bv[2] * cv[0] - bv[0] * cv[2]) +
          av[2] * (bv[0] * cv[1] - bv[1] * cv[0])
        lengths = [av, bv, cv].map { |vec| Math.sqrt(vec.sum { |value| value * value }) }
        return 0.0 if lengths.any?(&:zero?)

        ab = (0..2).sum { |axis| av[axis] * bv[axis] }
        bc = (0..2).sum { |axis| bv[axis] * cv[axis] }
        ca = (0..2).sum { |axis| cv[axis] * av[axis] }
        denominator = lengths[0] * lengths[1] * lengths[2] + ab * lengths[2] +
                      bc * lengths[0] + ca * lengths[1]
        2.0 * Math.atan2(determinant, denominator)
      end

      def takeoff_loop_volume(points)
        (1...(points.length - 1)).sum do |vertex|
          takeoff_tetrahedron(points[0], points[vertex], points[vertex + 1])
        end
      end

      # Newell normal vector (not normalised): its direction is all the volume
      # sign logic needs, and its magnitude is consistent with the polygon's
      # own winding.
      def takeoff_loop_normal(points)
        normal = [0.0, 0.0, 0.0]
        points.each_with_index do |point, index|
          other = points[(index + 1) % points.length]
          a = Array(point)
          b = Array(other)
          normal[0] += (a[1] - b[1]) * (a[2] + b[2])
          normal[1] += (a[2] - b[2]) * (a[0] + b[0])
          normal[2] += (a[0] - b[0]) * (a[1] + b[1])
        end
        normal
      end

      def takeoff_closed_shell?(faces)
        counts = Hash.new(0)
        faces.each do |outer, inner_loops|
          takeoff_check_deadline!
          ([outer] + inner_loops).each do |points|
            next if points.length < 3

            points.each_with_index do |point, index|
              other = points[(index + 1) % points.length]
              counts[[point, other].sort] += 1
            end
          end
        end
        !counts.empty? && counts.values.all? { |count| count == 2 }
      end

      # Return transformed loop points as arrays. Face#loops does not guarantee
      # that the outer loop comes first, so identify it by outer_loop or
      # Loop#outer? and treat the rest as openings. The number of opening loops
      # read is bounded while enumerating, before any vertex coordinates are
      # fetched: a face with more openings than the cap is flagged capped and
      # contributes neither area nor volume, instead of silently measuring a
      # prefix after walking every vertex of the full set.
      def takeoff_face_loops(face, matrix)
        outer = face.respond_to?(:outer_loop) ? face.outer_loop : nil
        # Iterate the host loop collection directly with an early break rather
        # than materialising all of its loops up front. The outer loop is
        # identified by identity against Face#outer_loop; for hosts without
        # that method it is the first loop reporting outer?.
        loops = if face.respond_to?(:loops)
                  face.loops
                else
                  [outer, *Array(face.respond_to?(:inner_loops) ? face.inner_loops : nil)].compact
                end
        capped = false
        capped_reason = nil
        outer_points = []
        inner_points = []
        openings_read = 0
        loops.each do |loop|
          is_outer = loop.equal?(outer) ||
                     (outer.nil? && loop.respond_to?(:outer?) && loop.outer?)
          # Once the opening cap is reached, stop pulling loops entirely: no
          # further loop object is yielded and no further vertex is read. The
          # outer loop is never skipped, even if it appears last.
          if openings_read >= MAX_TAKEOFF_OPENINGS && !is_outer
            capped = true
            capped_reason ||= 'max_openings'
            break
          end
          points, loop_capped = takeoff_loop_points(loop)
          capped ||= loop_capped
          capped_reason ||= 'max_loop_vertices' if loop_capped
          transformed = points.map { |point| takeoff_apply_matrix(matrix, point) }
          if !is_outer
            openings_read += 1
            inner_points << transformed if transformed.length >= 3
          elsif transformed.length >= 3
            outer_points = transformed
          end
        end
        { outer: outer_points, inner: inner_points, capped: capped, capped_reason: capped_reason }
      end

      # Return transformed loop points as arrays, capped while enumerating so
      # an unbounded host loop cannot be fully materialised first. The flag
      # tells the caller the polygon was truncated and cannot be measured.
      def takeoff_loop_points(loop)
        vertices = loop.respond_to?(:vertices) ? loop.vertices : []
        points = []
        size = 0
        vertices.each do |vertex|
          size += 1
          point = takeoff_endpoint(vertex)
          if points.length < MAX_TAKEOFF_LOOP_VERTICES &&
             point.respond_to?(:x) && point.respond_to?(:y) && point.respond_to?(:z)
            points << point
          end
          break if size > MAX_TAKEOFF_LOOP_VERTICES
        end
        [points, size > points.length]
      end

      def takeoff_point_key(point)
        [point.x.to_f, point.y.to_f, point.z.to_f]
      end

      def takeoff_tetrahedron(a, b, c)
        ax, ay, az = Array(a)
        bx, by, bz = Array(b)
        cx, cy, cz = Array(c)
        (
          (ax * ((by * cz) - (bz * cy))) -
          (ay * ((bx * cz) - (bz * cx))) +
          (az * ((bx * cy) - (by * cx)))
        ) / 6.0
      end

      def save_model(params)
        require_keys(params, %w[path overwrite])
        overwrite = params.key?('overwrite') ? boolean(params['overwrite'], 'overwrite') : false
        path = params.key?('path') ? output_file(params['path'], 'path', ['.skp']) : nil
        reject_existing(path, overwrite) if path && !same_path?(path, current_model_path)
        result = path ? model.save(path) : model.save
        raise 'SketchUp did not save the model' unless result

        saved_path = model.path.to_s.empty? ? path.to_s : model.path.to_s
        checks = []
        Verification.check_file_written!('model.save', checks, saved_path)
        Verification.check!('model.save', checks, 'model_not_modified', false, model.modified?)
        { 'path' => model.path.to_s, 'saved' => true, 'modified' => model.modified? }
          .merge(Verification.verified('model.save', checks))
      end

      def save_copy(params)
        require_keys(params, %w[path overwrite], %w[path])
        overwrite = params.key?('overwrite') ? boolean(params['overwrite'], 'overwrite') : false
        path = output_file(params['path'], 'path', ['.skp'])
        reject_existing(path, overwrite)
        result = model.save_copy(path)
        raise 'SketchUp did not save the model copy' unless result

        checks = []
        Verification.check_file_written!('model.save_copy', checks, path)
        { 'path' => path, 'saved' => true, 'current_model_path' => model.path.to_s }
          .merge(Verification.verified('model.save_copy', checks))
      end

      def validate_model(params)
        require_keys(params, [])
        invalid = model.entities.to_a.reject(&:valid?)
        {
          'valid' => model.valid? && invalid.empty?,
          'invalid_root_entity_ids' => invalid.map { |entity| persistent_id(entity) },
          'modified' => model.modified?,
          'root_entity_count' => model.entities.length
        }
      end

      def import_model(params)
        require_keys(params, %w[path options], %w[path])
        path = input_file(params['path'], 'path', IMPORT_EXTENSIONS)
        options = symbol_keyed_options(params.fetch('options', {}), 'options')
        before_count = model.entities.length
        result = options.empty? ? model.import(path) : model.import(path, options)
        raise "SketchUp import failed: #{path}" unless result

        after_count = model.entities.length
        checks = []
        # Import must not remove geometry. A count increase is the expected
        # outcome but is not asserted, because a legitimate import can add
        # nothing to the root context (for example a file that imports entirely
        # into a definition). Losing entities, however, is never legitimate.
        Verification.check_count_not_decreased!('model.import', checks, before_count, after_count)
        Verification.check!('model.import', checks, 'source_file_readable', true, File.file?(path))
        {
          'path' => path, 'imported' => true, 'root_entity_count' => after_count
        }.merge(Verification.verified('model.import', checks))
      end

      def export_model(params)
        require_keys(params, %w[path options overwrite], %w[path])
        overwrite = params.key?('overwrite') ? boolean(params['overwrite'], 'overwrite') : false
        path = output_file(params['path'], 'path', EXPORT_EXTENSIONS)
        reject_existing(path, overwrite)
        options = symbol_keyed_options(params.fetch('options', {}), 'options')
        result = options.empty? ? model.export(path) : model.export(path, options)
        raise "SketchUp export failed: #{path}" unless result

        checks = []
        Verification.check_file_written!('model.export', checks, path)
        { 'path' => path, 'exported' => true, 'exists' => File.file?(path) }
          .merge(Verification.verified('model.export', checks))
      end

      def add_box(params)
        require_keys(params, %w[origin width depth height unit name], %w[width depth height])
        unit = unit_name(params.fetch('unit', 'meters'))
        origin = point(params.fetch('origin', [0, 0, 0]), 'origin', unit)
        width = positive_length(params['width'], 'width', unit)
        depth = positive_length(params['depth'], 'depth', unit)
        height = positive_length(params['height'], 'height', unit)
        name = optional_string(params['name']) || 'DCC-MCP Box'
        created = nil
        checks = []
        with_operation('DCC Buddy Add Box') do
          group = model.entities.add_group
          group.name = name
          points = [
            origin,
            offset_point(origin, width, 0, 0),
            offset_point(origin, width, depth, 0),
            offset_point(origin, 0, depth, 0)
          ]
          face = group.entities.add_face(points)
          raise 'SketchUp could not create the box base face' unless face

          face.reverse! if face.normal.z.negative?
          face.pushpull(height)
          created = group
          verify_added_geometry('geometry.add_box', checks, group, name, [width, depth, height])
        end
        { 'entity' => entity_summary(created), 'unit' => unit }
          .merge(Verification.verified('geometry.add_box', checks))
      end

      def add_cylinder(params)
        require_keys(
          params,
          %w[center radius height segments unit name],
          %w[radius height]
        )
        unit = unit_name(params.fetch('unit', 'meters'))
        center = point(params.fetch('center', [0, 0, 0]), 'center', unit)
        radius = positive_length(params['radius'], 'radius', unit)
        height = positive_length(params['height'], 'height', unit)
        segments = integer(params.fetch('segments', 24), 'segments', 3, 128)
        name = optional_string(params['name']) || 'DCC-MCP Cylinder'
        created = nil
        checks = []
        with_operation('DCC Buddy Add Cylinder') do
          group = model.entities.add_group
          group.name = name
          edges = group.entities.add_circle(center, [0, 0, 1], radius, segments)
          face = group.entities.add_face(edges)
          raise 'SketchUp could not create the cylinder base face' unless face

          face.reverse! if face.normal.z.negative?
          face.pushpull(height)
          created = group
          verify_added_geometry(
            'geometry.add_cylinder', checks, group, name,
            [radius * 2, radius * 2, height]
          )
        end
        { 'entity' => entity_summary(created), 'segments' => segments, 'unit' => unit }
          .merge(Verification.verified('geometry.add_cylinder', checks))
      end

      # Shared read-back for the two primitives built by push-pulling a base
      # face. It proves three independent things: the group survives a round
      # trip through the persistent id index, it carries the requested name, and
      # the bounding box has the requested extents -- the last one is what
      # catches a pushpull that silently produced no volume.
      def verify_added_geometry(tool, checks, group, name, expected_extents)
        identifier = persistent_id(group)
        found = Verification.check_entity_present!(tool, checks, model, identifier)
        return if found.nil?

        Verification.check_entity_name!(tool, checks, found, name)
        Verification.check_extents!(tool, checks, found, expected_extents.map(&:to_f))
      end

      def group_entities(params)
        require_keys(params, %w[entity_ids name], %w[entity_ids])
        entities = root_entities(params['entity_ids'])
        name = optional_string(params['name']) || 'DCC-MCP Group'
        created = nil
        checks = []
        with_operation('DCC Buddy Group Entities') do
          created = model.entities.add_group(entities)
          created.name = name
          identifier = persistent_id(created)
          found = Verification.check_entity_present!('geometry.group', checks, model, identifier)
          unless found.nil?
            Verification.check_entity_name!('geometry.group', checks, found, name)
            Verification.check_group_members!('geometry.group', checks, found, entities.length)
          end
        end
        { 'entity' => entity_summary(created), 'grouped_count' => entities.length }
          .merge(Verification.verified('geometry.group', checks))
      end

      def transform_entity(params)
        require_keys(
          params,
          %w[entity_id translation rotation_axis rotation_degrees scale unit],
          %w[entity_id]
        )
        entity = root_entity(params['entity_id'])
        unit = unit_name(params.fetch('unit', 'meters'))
        translation = vector(params.fetch('translation', [0, 0, 0]), 'translation', unit)
        axis = numeric_triplet(params.fetch('rotation_axis', [0, 0, 1]), 'rotation_axis')
        raise ArgumentError, 'rotation_axis must not be zero' if axis.all?(&:zero?)

        degrees = number(params.fetch('rotation_degrees', 0), 'rotation_degrees', -360_000, 360_000)
        scale = scale_triplet(params.fetch('scale', [1, 1, 1]))
        center = entity.respond_to?(:bounds) ? entity.bounds.center : Geom::Point3d.new(0, 0, 0)
        before_center = entity.respond_to?(:bounds) ? Verification.centre(entity.bounds) : nil
        transformation = Geom::Transformation.translation(translation)
        transformation *= Geom::Transformation.rotation(center, axis, degrees.degrees)
        transformation *= Geom::Transformation.scaling(center, *scale)
        checks = []
        with_operation('DCC Buddy Transform Entity') do
          unless model.entities.transform_entities(transformation, [entity])
            raise "SketchUp could not transform entity: #{persistent_id(entity)}"
          end

          # transform_entities returns an entity array on some builds and a
          # truthy count on others, so the return value is not a success
          # signal. The read-back is: rotation and scaling are applied about
          # the entity centre, which leaves the centre invariant, so the centre
          # must have moved by exactly the requested translation.
          if before_center && entity.respond_to?(:bounds)
            Verification.check_center_moved!(
              'entity.transform', checks, entity, before_center, translation
            )
          else
            Verification.check!('entity.transform', checks, 'entity_present', true, entity.valid?)
          end
        end
        { 'entity' => entity_summary(entity), 'unit' => unit }
          .merge(Verification.verified('entity.transform', checks))
      end

      def rename_entity(params)
        require_keys(params, %w[entity_id name], %w[entity_id name])
        entity = entity(params['entity_id'])
        raise ArgumentError, 'entity does not support names' unless entity.respond_to?(:name=)

        name = non_empty_string(params['name'], 'name')
        checks = []
        with_operation('DCC Buddy Rename Entity') do
          entity.name = name
          Verification.check_entity_present!(
            'entity.rename', checks, model, persistent_id(entity)
          )
          Verification.check_entity_name!('entity.rename', checks, entity, name)
        end
        { 'entity' => entity_summary(entity) }
          .merge(Verification.verified('entity.rename', checks))
      end

      def erase_entities(params)
        require_keys(params, %w[entity_ids], %w[entity_ids])
        entities = root_entities(params['entity_ids'])
        ids = entities.map { |item| persistent_id(item) }
        checks = []
        with_operation('DCC Buddy Erase Entities') do
          model.entities.erase_entities(entities)
          Verification.check_absent!('entity.erase', checks, model, ids, 'entity')
        end
        { 'erased_entity_ids' => ids, 'erased_count' => ids.length }
          .merge(Verification.verified('entity.erase', checks))
      end

      def select_entities(params)
        require_keys(params, %w[entity_ids replace], %w[entity_ids])
        entities = entities(params['entity_ids'])
        replace = params.key?('replace') ? boolean(params['replace'], 'replace') : true
        requested = entities.map { |item| persistent_id(item) }
        checks = []
        model.selection.clear if replace
        model.selection.add(entities)
        # Selection is not wrapped in an undo operation: SketchUp does not
        # commit selection changes as a model operation, and aborting one would
        # discard nothing while reporting a rollback that never happened.
        Verification.check_selection!('entity.select', checks, model, requested)
        {
          'selected_entity_ids' => model.selection.map { |item| persistent_id(item) },
          'selection_count' => model.selection.length
        }.merge(Verification.verified('entity.select', checks))
      end

      def list_materials(params)
        require_keys(params, [])
        values = model.materials.map { |material| material_summary(material) }
        { 'materials' => values, 'total' => values.length }
      end

      def create_material(params)
        require_keys(params, %w[name color alpha texture_path], %w[name])
        name = non_empty_string(params['name'], 'name')
        raise ArgumentError, "material already exists: #{name}" if find_material(name, false)

        created = nil
        checks = []
        with_operation('DCC Buddy Create Material') do
          created = model.materials.add(name)
          apply_material_values(created, params)
          Verification.check_material!(
            'materials.create', checks, model, name, material_expectations(params)
          )
          if params.key?('texture_path')
            Verification.check_material_texture!('materials.create', checks, model, name)
          end
        end
        { 'material' => material_summary(created) }
          .merge(Verification.verified('materials.create', checks))
      end

      # The values a material must report back after create/update. Only the
      # fields the caller actually supplied are asserted: a read-back that
      # demanded defaults would fail on any host that fills them differently.
      def material_expectations(params)
        values = {}
        values['color'] = color_values(params['color']) if params.key?('color')
        values['alpha'] = number(params['alpha'], 'alpha', 0, 1).to_f if params.key?('alpha')
        values
      end

      def update_material(params)
        require_keys(
          params,
          %w[name new_name color alpha texture_path clear_texture],
          %w[name]
        )
        material = find_material(params['name'])
        expected_name = params.key?('new_name') ? non_empty_string(params['new_name'], 'new_name') : material.name.to_s
        checks = []
        with_operation('DCC Buddy Update Material') do
          if params.key?('new_name')
            new_name = non_empty_string(params['new_name'], 'new_name')
            existing = find_material(new_name, false)
            raise ArgumentError, "material already exists: #{new_name}" if existing && existing != material

            material.name = new_name
          end
          if params.key?('clear_texture') && boolean(params['clear_texture'], 'clear_texture')
            material.texture = nil
          end
          apply_material_values(material, params)
          Verification.check_material!(
            'materials.update', checks, model, expected_name, material_expectations(params)
          )
          if params.key?('clear_texture') && boolean(params['clear_texture'], 'clear_texture')
            Verification.check_material_texture!(
              'materials.update', checks, model, expected_name, false
            )
          elsif params.key?('texture_path')
            Verification.check_material_texture!('materials.update', checks, model, expected_name)
          end
        end
        { 'material' => material_summary(material) }
          .merge(Verification.verified('materials.update', checks))
      end

      def assign_material(params)
        require_keys(params, %w[entity_id material side], %w[entity_id material])
        item = entity(params['entity_id'])
        material = find_material(params['material'])
        side = params.fetch('side', 'front').to_s
        raise ArgumentError, 'side must be front, back, or both' unless %w[front back both].include?(side)
        if %w[back both].include?(side) && !item.respond_to?(:back_material=)
          raise ArgumentError, 'back material is supported only by face-like entities'
        end

        checks = []
        with_operation('DCC Buddy Assign Material') do
          item.material = material if %w[front both].include?(side)
          item.back_material = material if %w[back both].include?(side)
          Verification.check_assigned_material!('materials.assign', checks, item, material, side)
        end
        { 'entity' => entity_summary(item), 'material' => material_summary(material), 'side' => side }
          .merge(Verification.verified('materials.assign', checks))
      end

      def remove_material(params)
        require_keys(params, %w[name], %w[name])
        material = find_material(params['name'])
        raise ArgumentError, "material is in use: #{material.name}" if material_in_use?(material)

        name = material.name.to_s
        checks = []
        with_operation('DCC Buddy Remove Material') do
          raise "SketchUp could not remove material: #{name}" unless model.materials.remove(material)

          Verification.check_material_absent!('materials.remove', checks, model, name)
        end
        { 'removed_material' => name }
          .merge(Verification.verified('materials.remove', checks))
      end

      def list_scenes(params)
        require_keys(params, [])
        values = model.pages.map { |page| scene_summary(page) }
        { 'scenes' => values, 'total' => values.length }
      end

      def create_scene(params)
        require_keys(params, %w[name description include_in_animation], %w[name])
        name = non_empty_string(params['name'], 'name')
        raise ArgumentError, "scene already exists: #{name}" if find_scene(name, false)

        created = nil
        checks = []
        expected_description = params['description'].to_s if params.key?('description')
        with_operation('DCC Buddy Create Scene') do
          created = model.pages.add(name)
          created.description = params['description'].to_s if params.key?('description')
          if params.key?('include_in_animation') && created.respond_to?(:include_in_animation=)
            created.include_in_animation = boolean(params['include_in_animation'], 'include_in_animation')
          end
          Verification.check_scene!('scenes.create', checks, model, name, expected_description)
        end
        { 'scene' => scene_summary(created) }
          .merge(Verification.verified('scenes.create', checks))
      end

      def update_scene(params)
        require_keys(
          params,
          %w[name new_name description include_in_animation capture_current_view],
          %w[name]
        )
        page = find_scene(params['name'])
        expected_name = params.key?('new_name') ? non_empty_string(params['new_name'], 'new_name') : page.name.to_s
        expected_description = params['description'].to_s if params.key?('description')
        checks = []
        with_operation('DCC Buddy Update Scene') do
          if params.key?('new_name')
            new_name = non_empty_string(params['new_name'], 'new_name')
            existing = find_scene(new_name, false)
            raise ArgumentError, "scene already exists: #{new_name}" if existing && existing != page

            page.name = new_name
          end
          page.description = params['description'].to_s if params.key?('description')
          if params.key?('include_in_animation') && page.respond_to?(:include_in_animation=)
            page.include_in_animation = boolean(params['include_in_animation'], 'include_in_animation')
          end
          if params.key?('capture_current_view') && boolean(params['capture_current_view'], 'capture_current_view')
            raise "SketchUp could not update scene: #{page.name}" unless page.update(PAGE_USE_ALL)
          end
          Verification.check_scene!('scenes.update', checks, model, expected_name, expected_description)
        end
        { 'scene' => scene_summary(page) }
          .merge(Verification.verified('scenes.update', checks))
      end

      def remove_scene(params)
        require_keys(params, %w[name], %w[name])
        page = find_scene(params['name'])
        name = page.name.to_s
        checks = []
        with_operation('DCC Buddy Remove Scene') do
          raise "SketchUp could not remove scene: #{name}" unless model.pages.erase(page)

          Verification.check_scene_absent!('scenes.remove', checks, model, name)
        end
        { 'removed_scene' => name }
          .merge(Verification.verified('scenes.remove', checks))
      end

      def list_tags(params)
        require_keys(params, [])
        values = model.layers.map { |layer| tag_summary(layer) }
        { 'tags' => values, 'total' => values.length, 'active_tag' => model.active_layer.name.to_s }
      end

      def create_tag(params)
        require_keys(params, %w[name visible], %w[name])
        name = non_empty_string(params['name'], 'name')
        raise ArgumentError, "tag already exists: #{name}" if find_tag(name, false)

        created = nil
        checks = []
        expected_visible = boolean(params['visible'], 'visible') if params.key?('visible')
        with_operation('DCC Buddy Create Tag') do
          created = model.layers.add(name)
          created.visible = boolean(params['visible'], 'visible') if params.key?('visible')
          Verification.check_tag!('tags.create', checks, model, name, expected_visible)
        end
        { 'tag' => tag_summary(created) }
          .merge(Verification.verified('tags.create', checks))
      end

      def assign_tag(params)
        require_keys(params, %w[entity_id tag], %w[entity_id tag])
        item = entity(params['entity_id'])
        tag = find_tag(params['tag'])
        raise ArgumentError, 'entity does not support tags' unless item.respond_to?(:layer=)

        checks = []
        with_operation('DCC Buddy Assign Tag') do
          item.layer = tag
          Verification.check_assigned_tag!('tags.assign', checks, item, tag)
        end
        { 'entity' => entity_summary(item), 'tag' => tag_summary(tag) }
          .merge(Verification.verified('tags.assign', checks))
      end

      def remove_tag(params)
        require_keys(params, %w[name], %w[name])
        tag = find_tag(params['name'])
        raise ArgumentError, 'the default Untagged tag cannot be removed' if tag == model.layers[0]
        raise ArgumentError, "tag is in use: #{tag.name}" if tag_in_use?(tag)

        name = tag.name.to_s
        checks = []
        with_operation('DCC Buddy Remove Tag') do
          raise "SketchUp could not remove tag: #{name}" unless model.layers.remove(tag)

          Verification.check_tag_absent!('tags.remove', checks, model, name)
        end
        { 'removed_tag' => name }
          .merge(Verification.verified('tags.remove', checks))
      end

      def model
        Sketchup.active_model || raise('No active SketchUp model')
      end

      def with_operation(name)
        started = model.start_operation(name, true)
        raise "SketchUp could not start operation: #{name}" unless started

        result = yield
        raise "SketchUp could not commit operation: #{name}" unless model.commit_operation

        started = false
        result
      rescue StandardError
        model.abort_operation if started
        raise
      end

      def entity(value)
        id = integer(value, 'entity_id', 1)
        found = model.find_entity_by_persistent_id(id)
        found = found.first if found.is_a?(Array)
        raise ArgumentError, "entity was not found: #{id}" unless found&.valid?

        found
      end

      def entities(values)
        entity_id_array(values).map { |value| entity(value) }
      end

      def root_entity(value)
        found = entity(value)
        raise ArgumentError, 'entity must be in the model root context' unless model.entities.to_a.include?(found)

        found
      end

      def root_entities(values)
        entity_id_array(values).map { |value| root_entity(value) }
      end

      def entity_summary(item)
        summary = {
          'persistent_id' => persistent_id(item),
          'entity_id' => item.entityID,
          'type' => item.typename.to_s,
          'valid' => item.valid?,
          'hidden' => item.respond_to?(:hidden?) ? item.hidden? : false,
          'locked' => item.respond_to?(:locked?) ? item.locked? : false
        }
        summary['name'] = item.name.to_s if item.respond_to?(:name)
        summary['tag'] = item.layer.name.to_s if item.respond_to?(:layer) && item.layer
        if item.respond_to?(:material)
          summary['material'] = item.material ? item.material.display_name.to_s : nil
        end
        summary['bounds'] = bounds_summary(item.bounds) if item.respond_to?(:bounds)
        summary
      end

      def persistent_id(item)
        raise 'entity does not expose a persistent id' unless item.respond_to?(:persistent_id)

        item.persistent_id
      end

      def bounds_summary(bounds)
        {
          'empty' => bounds.empty?,
          'min' => point_array(bounds.min),
          'max' => point_array(bounds.max),
          'width' => bounds.width.to_f,
          'height' => bounds.height.to_f,
          'depth' => bounds.depth.to_f,
          'unit' => 'inches'
        }
      end

      def material_summary(material)
        color = material.color
        {
          'name' => material.name.to_s,
          'display_name' => material.display_name.to_s,
          'color' => [color.red, color.green, color.blue],
          'alpha' => material.alpha.to_f,
          'texture_path' => material.texture ? material.texture.filename.to_s : nil
        }
      end

      def apply_material_values(material, params)
        if params.key?('color')
          values = color_values(params['color'])
          material.color = Sketchup::Color.new(*values)
        end
        material.alpha = number(params['alpha'], 'alpha', 0, 1) if params.key?('alpha')
        if params.key?('texture_path')
          material.texture = input_file(params['texture_path'], 'texture_path', %w[.bmp .jpg .jpeg .png .tif .tiff])
        end
      end

      def find_material(value, required = true)
        name = non_empty_string(value, 'material')
        found = model.materials.find { |material| material.name.to_s == name || material.display_name.to_s == name }
        raise ArgumentError, "material was not found: #{name}" if required && !found

        found
      end

      def material_in_use?(material)
        each_drawing_element.any? do |item|
          (item.respond_to?(:material) && item.material == material) ||
            (item.respond_to?(:back_material) && item.back_material == material)
        end
      end

      def scene_summary(page)
        {
          'name' => page.name.to_s,
          'description' => page.description.to_s,
          'include_in_animation' => page.respond_to?(:include_in_animation?) ? page.include_in_animation? : true,
          'delay_time' => page.respond_to?(:delay_time) ? page.delay_time.to_f : nil,
          'transition_time' => page.respond_to?(:transition_time) ? page.transition_time.to_f : nil
        }
      end

      def find_scene(value, required = true)
        name = non_empty_string(value, 'scene')
        found = model.pages.find { |page| page.name.to_s == name }
        raise ArgumentError, "scene was not found: #{name}" if required && !found

        found
      end

      def tag_summary(tag)
        {
          'name' => tag.name.to_s,
          'visible' => tag.visible?,
          'active' => tag == model.active_layer,
          'default' => tag == model.layers[0]
        }
      end

      def find_tag(value, required = true)
        name = non_empty_string(value, 'tag')
        found = model.layers.find { |tag| tag.name.to_s == name }
        raise ArgumentError, "tag was not found: #{name}" if required && !found

        found
      end

      def tag_in_use?(tag)
        each_drawing_element.any? { |item| item.respond_to?(:layer) && item.layer == tag }
      end

      def each_drawing_element
        values = []
        model.entities.each { |entity| values << entity }
        model.definitions.each do |definition|
          definition.entities.each { |entity| values << entity }
        end
        values
      end

      def probe_entry(entry)
        text = entry.to_s
        unless PROBE_ENTRY_PATTERN.match?(text)
          raise ArgumentError, "probe entry must be Owner#symbol or Owner.symbol: #{entry.inspect}"
        end

        owner_name, symbol = text.split(/#(?!.*#)|\.(?!.*\.)/)
        owner = resolve_probe_owner(owner_name)
        {
          'owner' => owner_name,
          'symbol' => symbol,
          'present' => probe_present?(owner, symbol)
        }
      end

      def resolve_probe_owner(owner_name)
        owner_name.to_s.split('::').reduce(Object) do |namespace, segment|
          return nil unless namespace.const_defined?(segment, false)

          namespace.const_get(segment, false)
        end
      rescue NameError
        nil
      end

      # A symbol is present when the owner answers to it either as an instance
      # method or as a singleton method. `#alpha=` style setters are instance
      # methods, `Sketchup.version` style accessors are singleton methods.
      def probe_present?(owner, symbol)
        return false if owner.nil?

        name = symbol.to_sym
        owner.instance_methods.include?(name) ||
          owner.private_instance_methods.include?(name) ||
          owner.respond_to?(name)
      rescue StandardError
        false
      end

      def require_keys(params, allowed, required = [])
        unexpected = params.keys - allowed
        raise ArgumentError, "Unexpected parameters: #{unexpected.sort.join(', ')}" unless unexpected.empty?

        missing = required - params.keys
        raise ArgumentError, "Missing required parameters: #{missing.sort.join(', ')}" unless missing.empty?
      end

      def non_empty_string(value, name)
        raise ArgumentError, "#{name} must be a string" unless value.is_a?(String)

        text = value.strip
        raise ArgumentError, "#{name} must be a non-empty string" if text.empty?

        text
      end

      def optional_string(value)
        return nil if value.nil?
        raise ArgumentError, 'value must be a string' unless value.is_a?(String)

        text = value.strip
        text.empty? ? nil : text
      end

      def boolean(value, name)
        raise ArgumentError, "#{name} must be a boolean" unless value == true || value == false

        value
      end

      def number(value, name, minimum = nil, maximum = nil)
        raise ArgumentError, "#{name} must be numeric" unless value.is_a?(Numeric) && !value.is_a?(Complex)

        result = value.to_f
        raise ArgumentError, "#{name} must be finite" unless result.finite?
        raise ArgumentError, "#{name} must be at least #{minimum}" if minimum && result < minimum
        raise ArgumentError, "#{name} must be at most #{maximum}" if maximum && result > maximum

        result
      end

      def integer(value, name, minimum = nil, maximum = nil)
        raise ArgumentError, "#{name} must be an integer" unless value.is_a?(Integer)
        raise ArgumentError, "#{name} must be at least #{minimum}" if minimum && value < minimum
        raise ArgumentError, "#{name} must be at most #{maximum}" if maximum && value > maximum

        value
      end

      def non_empty_array(value, name)
        raise ArgumentError, "#{name} must be a non-empty array" unless value.is_a?(Array) && !value.empty?

        value
      end

      def entity_id_array(value)
        values = non_empty_array(value, 'entity_ids')
        raise ArgumentError, 'entity_ids must contain at most 500 values' if values.length > 500

        ids = values.map { |item| integer(item, 'entity_ids', 1) }
        raise ArgumentError, 'entity_ids must be unique' unless ids.uniq.length == ids.length

        ids
      end

      def numeric_triplet(value, name)
        raise ArgumentError, "#{name} must contain three numbers" unless value.is_a?(Array) && value.length == 3

        value.map { |item| number(item, name) }
      end

      def scale_triplet(value)
        values = numeric_triplet(value, 'scale')
        raise ArgumentError, 'scale values must be greater than zero' unless values.all?(&:positive?)

        values
      end

      def color_values(value)
        raise ArgumentError, 'color must contain three integer channels' unless value.is_a?(Array) && value.length == 3

        value.map { |item| integer(item, 'color', 0, 255) }
      end

      def unit_name(value)
        name = value.to_s.downcase
        raise ArgumentError, "unit must be one of: #{UNIT_FACTORS.keys.join(', ')}" unless UNIT_FACTORS.key?(name)

        name
      end

      def positive_length(value, name, unit)
        number(value, name, 0.000_001) * UNIT_FACTORS.fetch(unit)
      end

      def point(value, name, unit)
        Geom::Point3d.new(*numeric_triplet(value, name).map { |item| item * UNIT_FACTORS.fetch(unit) })
      end

      def vector(value, name, unit)
        numeric_triplet(value, name).map { |item| item * UNIT_FACTORS.fetch(unit) }
      end

      def offset_point(origin, x, y, z)
        Geom::Point3d.new(origin.x + x, origin.y + y, origin.z + z)
      end

      def point_array(value)
        [value.x.to_f, value.y.to_f, value.z.to_f]
      end

      def current_model_path
        path = model.path.to_s
        path.empty? ? nil : File.expand_path(path)
      end

      def same_path?(left, right)
        return false if left.nil? || right.nil?
        return File.identical?(left, right) if File.exist?(left) && File.exist?(right)

        File::ALT_SEPARATOR == '\\' ? left.casecmp?(right) : left == right
      rescue SystemCallError
        File::ALT_SEPARATOR == '\\' ? left.casecmp?(right) : left == right
      end

      def input_file(value, name, extensions)
        path = absolute_path(value, name)
        raise ArgumentError, "#{name} must be an existing file" unless File.file?(path)

        validate_extension(path, name, extensions)
      end

      def output_file(value, name, extensions)
        path = absolute_path(value, name)
        raise ArgumentError, "#{name} parent directory does not exist" unless File.directory?(File.dirname(path))

        validate_extension(path, name, extensions)
      end

      def absolute_path(value, name)
        text = non_empty_string(value, name)
        raise ArgumentError, "#{name} must be an absolute path" unless Pathname.new(text).absolute?

        File.expand_path(text)
      end

      def validate_extension(path, name, extensions)
        extension = File.extname(path).downcase
        unless extensions.include?(extension)
          raise ArgumentError, "#{name} must use one of: #{extensions.sort.join(', ')}"
        end

        path
      end

      def reject_existing(path, overwrite)
        return unless File.exist?(path)
        return if overwrite == true

        raise ArgumentError, "output already exists; set overwrite=true: #{path}"
      end

      def symbol_keyed_options(value, name)
        raise ArgumentError, "#{name} must be an object" unless value.is_a?(Hash)
        raise ArgumentError, "#{name} must contain at most #{MAX_OPTION_KEYS} keys" if value.length > MAX_OPTION_KEYS
        raise ArgumentError, "#{name} keys must be strings" unless value.keys.all? { |key| key.is_a?(String) }

        value.each_with_object({}) do |(key, option_value), options|
          unless OPTION_KEY_PATTERN.match?(key)
            raise ArgumentError, "#{name} key must match #{OPTION_KEY_PATTERN.inspect}: #{key.inspect}"
          end

          options[key.to_sym] = option_value
        end
      end
    end
  end
end
