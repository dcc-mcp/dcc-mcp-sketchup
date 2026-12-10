# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative 'sketchup_fakes'
require_relative '../../src/dcc_mcp_sketchup/sketchup_plugin/commands'

# Contract tests for the bounded Ruby command map.
#
# These run against tests/ruby/sketchup_fakes.rb, an in-memory stub of the
# SketchUp API. That makes them contract evidence, not host evidence: they prove
# the command layer honours its contract (parameter validation, one undo
# operation per mutation, and a post-write read-back that disagrees loudly), not
# that a real SketchUp executed the commands. See compat_matrix.json, which
# records that bound explicitly.
class CommandsTest < Minitest::Test
  def setup
    FakeIds.reset!
    Sketchup.active_model = FakeModel.new
    @commands = DccMcp::SketchupAdapter::Commands.new
  end

  def model
    Sketchup.active_model
  end

  def box_params(overrides = {})
    {
      'width' => 2.0, 'depth' => 1.0, 'height' => 0.5,
      'unit' => 'meters', 'name' => 'RubySmoke'
    }.merge(overrides)
  end

  # --- existing contract -------------------------------------------------

  def test_ping_reports_bounded_command_map
    result = @commands.execute('diagnostics.ping', {})

    assert_equal 'ok', result['status']
    assert_equal '2026.0', result['sketchup_version']
    assert_equal RUBY_VERSION, result['ruby_version']
    assert_equal 30, result['command_count']
    assert_equal Process.pid, result['host_pid']
    assert_equal DccMcp::SketchupAdapter::Commands::ADAPTER_VERSION, result['adapter_version']
    assert_equal File.expand_path('../../src/dcc_mcp_sketchup/sketchup_plugin', __dir__), result['plugin_path']
  end

  def test_adapter_version_matches_python_package_version
    version_file = File.expand_path('../../src/dcc_mcp_sketchup/__version__.py', __dir__)
    package_version = File.read(version_file).match(/__version__ = ["']([^"']+)["']/)[1]

    assert_equal package_version, DccMcp::SketchupAdapter::Commands::ADAPTER_VERSION
  end

  def test_add_box_uses_one_undo_operation_and_returns_persistent_id
    result = @commands.execute('geometry.add_box', box_params)

    assert_equal 101, result.dig('entity', 'persistent_id')
    assert_equal 'RubySmoke', model.entities.to_a.first.name
    assert_in_delta 19.685, model.entities.to_a.first.entities.face.pushed, 0.001
    assert_equal 1, model.commits
    assert_equal 0, model.aborts
  end

  def test_expired_request_is_rejected_before_host_access
    error = assert_raises(RuntimeError) do
      @commands.execute(
        'model.inspect',
        '_dcc_mcp_deadline_unix_ms' => ((Time.now.to_f - 1) * 1000).to_i
      )
    end

    assert_match(/expired/, error.message)
  end

  def test_unknown_command_is_rejected
    error = assert_raises(ArgumentError) { @commands.execute('ruby.eval', {}) }

    assert_match(/Unsupported SketchUp command/, error.message)
  end

  def test_import_converts_bounded_json_option_keys_to_symbols
    Dir.mktmpdir do |directory|
      path = File.join(directory, 'source.dae')
      File.write(path, '<COLLADA/>')

      @commands.execute(
        'model.import',
        'path' => path,
        'options' => { 'units' => 'model', 'merge_coplanar_faces' => true }
      )

      assert_equal path, model.import_call[0]
      assert_equal({ units: 'model', merge_coplanar_faces: true }, model.import_call[1])
    end
  end

  def test_export_accepts_current_official_format_and_symbolizes_options
    Dir.mktmpdir do |directory|
      path = File.join(directory, 'scene.glb')

      @commands.execute('model.export', 'path' => path, 'options' => { 'selectionset_only' => false })

      assert_equal path, model.export_call[0]
      assert_equal({ selectionset_only: false }, model.export_call[1])
    end
  end

  def test_import_rejects_unbounded_or_invalid_option_keys
    Dir.mktmpdir do |directory|
      path = File.join(directory, 'source.dae')
      File.write(path, '<COLLADA/>')
      too_many = 65.times.to_h { |index| ["option_#{index}", true] }

      error = assert_raises(ArgumentError) do
        @commands.execute('model.import', 'path' => path, 'options' => too_many)
      end
      assert_match(/at most 64 keys/, error.message)

      error = assert_raises(ArgumentError) do
        @commands.execute('model.import', 'path' => path, 'options' => { 'not-valid!' => true })
      end
      assert_match(/must match/, error.message)
    end
  end

  def test_failed_material_removal_aborts_the_undo_operation
    model.materials.add('Surface')
    model.materials.remove_result = false

    error = assert_raises(RuntimeError) do
      @commands.execute('materials.remove', 'name' => 'Surface')
    end

    assert_match(/could not remove material/, error.message)
    assert_equal 0, model.commits
    assert_equal 1, model.aborts
  end

  def test_string_parameters_do_not_coerce_other_json_types
    error = assert_raises(ArgumentError) do
      @commands.execute('geometry.add_box', 'width' => 1, 'depth' => 1, 'height' => 1, 'name' => 42)
    end

    assert_match(/must be a string/, error.message)
  end

  # --- api probe (drives the doctor's compatibility matrix check) ---------

  def test_api_probe_reports_presence_for_each_requested_symbol
    result = @commands.execute(
      'diagnostics.api_probe',
      'symbols' => ['Sketchup::Color#red', 'Sketchup::Nonexistent#method']
    )

    probe = result['probe']
    assert_equal 2, probe.length
    assert_equal true, probe[0]['present']
    assert_equal 'Sketchup::Color', probe[0]['owner']
    assert_equal 'red', probe[0]['symbol']
    assert_equal false, probe[1]['present']
    assert_equal RUBY_VERSION, result['ruby_version']
  end

  def test_api_probe_rejects_malformed_symbols
    error = assert_raises(ArgumentError) do
      @commands.execute('diagnostics.api_probe', 'symbols' => ['not a symbol'])
    end

    assert_match(/Owner#symbol/, error.message)
  end

  def test_api_probe_requires_symbols
    assert_raises(ArgumentError) { @commands.execute('diagnostics.api_probe', {}) }
  end

  # --- post-write read-back ----------------------------------------------

  def test_add_box_returns_verified_extents
    result = @commands.execute('geometry.add_box', box_params)
    verification = result['verification']

    assert_equal true, verification['verified']
    assert_equal 'geometry.add_box', verification['tool']
    assert_equal '2026.0', verification['host_version']
    names = verification['checks'].map { |check| check['check'] }
    assert_includes names, 'entity_present'
    assert_includes names, 'entity_name'
    assert_includes names, 'bounds_extents'

    # 2m x 1m x 0.5m expressed in inches, which is the unit bounds report.
    extents = verification['checks'].find { |check| check['check'] == 'bounds_extents' }
    assert_in_delta 78.740, extents['expected'][0], 0.001
    assert_in_delta 39.370, extents['expected'][1], 0.001
    assert_in_delta 19.685, extents['expected'][2], 0.001
    assert_equal extents['expected'], extents['actual']
  end

  def test_add_box_rejects_geometry_that_does_not_match_the_request
    # Simulate a pushpull that returned without producing the requested volume:
    # every newly created group reports a degenerate 1x1x1 bounding box.
    original = FakeGroup.instance_method(:apply_extents)
    FakeGroup.define_method(:apply_extents) do |_points, _height|
      @bounds = FakeBounds.new(1, 1, 1)
    end

    error = assert_raises(DccMcp::SketchupAdapter::VerificationFailure) do
      @commands.execute('geometry.add_box', box_params)
    end

    assert_match(/bounds_extents/, error.message)
    assert_match(/host SketchUp 2026.0/, error.message)
    assert_equal 'bounds_extents', error.payload['check']
    assert_equal 'geometry.add_box', error.payload['tool']
    assert_equal '2026.0', error.payload['host_version']
    assert_equal DccMcp::SketchupAdapter::Verification::ERROR_CODE, error.payload['code']

    # The read-back runs inside the undo operation, so a disagreement aborts it
    # instead of committing geometry that does not match the request.
    assert_equal 0, model.commits
    assert_equal 1, model.aborts
  ensure
    FakeGroup.define_method(:apply_extents, original)
  end

  def test_add_cylinder_returns_verified_diameter_and_height
    result = @commands.execute(
      'geometry.add_cylinder',
      'radius' => 0.5, 'height' => 2.0, 'unit' => 'meters'
    )
    extents = result['verification']['checks'].find { |check| check['check'] == 'bounds_extents' }

    assert_in_delta 39.370, extents['expected'][0], 0.001
    assert_in_delta 39.370, extents['expected'][1], 0.001
    assert_in_delta 78.740, extents['expected'][2], 0.001
    assert_equal extents['expected'], extents['actual']
  end

  def test_group_entities_verifies_the_members_were_moved_into_the_group
    first = model.entities.add_group
    second = model.entities.add_group

    result = @commands.execute('geometry.group', 'entity_ids' => [first.persistent_id, second.persistent_id])
    members = result['verification']['checks'].find { |check| check['check'] == 'group_member_count' }

    assert_equal 2, members['expected']
    assert_equal 2, members['actual']
  end

  def test_rename_entity_verifies_the_new_name
    group = model.entities.add_group

    result = @commands.execute('entity.rename', 'entity_id' => group.persistent_id, 'name' => 'Wall')
    rename = result['verification']['checks'].find { |check| check['check'] == 'entity_name' }

    assert_equal 'Wall', rename['expected']
    assert_equal 'Wall', rename['actual']
  end

  def test_rename_entity_rejects_a_name_that_did_not_stick
    group = model.entities.add_group
    # Simulate a host that accepted the setter but did not apply it.
    group.define_singleton_method(:name) { 'Stale' }

    error = assert_raises(DccMcp::SketchupAdapter::VerificationFailure) do
      @commands.execute('entity.rename', 'entity_id' => group.persistent_id, 'name' => 'Wall')
    end

    assert_equal 'entity_name', error.payload['check']
    assert_equal 'Wall', error.payload['expected']
    assert_equal 'Stale', error.payload['actual']
  end

  def test_erase_entities_verifies_nothing_resolves_afterwards
    group = model.entities.add_group

    result = @commands.execute('entity.erase', 'entity_ids' => [group.persistent_id])
    absent = result['verification']['checks'].find { |check| check['check'] == 'entity_absent' }

    assert_equal [], absent['expected']
    assert_equal [], absent['actual']
    assert_equal 0, model.entities.length
  end

  def test_select_entities_verifies_the_selection
    group = model.entities.add_group

    result = @commands.execute('entity.select', 'entity_ids' => [group.persistent_id])
    selected = result['verification']['checks'].find { |check| check['check'] == 'selection_contains' }

    assert_equal [group.persistent_id], selected['expected']
    assert_equal [group.persistent_id], selected['actual']
  end

  def test_transform_entity_verifies_the_centre_moved_by_the_translation
    group = model.entities.add_group
    group.drift_bounds(2, 2, 2)

    result = @commands.execute(
      'entity.transform',
      'entity_id' => group.persistent_id,
      'translation' => [1, 0, 0],
      'unit' => 'meters'
    )
    centre = result['verification']['checks'].find { |check| check['check'] == 'bounds_center' }

    # The centre starts at (1, 1, 1) and the translation is 1m = 39.37 inches.
    assert_in_delta 1 + 39.370, centre['expected'][0], 0.001
    assert_equal centre['expected'], centre['actual']
  end

  def test_transform_entity_rejects_a_transform_that_did_not_move_the_entity
    group = model.entities.add_group
    group.drift_bounds(2, 2, 2)
    model.entities.define_singleton_method(:transform_entities) { |_transformation, list| list }

    error = assert_raises(DccMcp::SketchupAdapter::VerificationFailure) do
      @commands.execute(
        'entity.transform',
        'entity_id' => group.persistent_id,
        'translation' => [1, 0, 0],
        'unit' => 'meters'
      )
    end

    assert_equal 'bounds_center', error.payload['check']
    refute_equal error.payload['expected'], error.payload['actual']
  end

  def test_material_create_verifies_the_applied_values
    result = @commands.execute(
      'materials.create', 'name' => 'Brick', 'color' => [10, 20, 30], 'alpha' => 0.5
    )
    checks = result['verification']['checks'].map { |check| check['check'] }

    assert_includes checks, 'material_present'
    assert_includes checks, 'material_color'
    assert_includes checks, 'material_alpha'
    assert_equal [10, 20, 30], result['verification']['checks'].find { |c| c['check'] == 'material_color' }['actual']
    assert_in_delta 0.5, result['verification']['checks'].find { |c| c['check'] == 'material_alpha' }['actual'], 1e-9
  end

  def test_material_create_rejects_an_alpha_that_was_not_applied
    model.materials.define_singleton_method(:add) do |name|
      material = Sketchup::Material.new(name)
      material.define_singleton_method(:alpha) { 1.0 }
      @values << material
      material
    end

    error = assert_raises(DccMcp::SketchupAdapter::VerificationFailure) do
      @commands.execute('materials.create', 'name' => 'Brick', 'alpha' => 0.25)
    end

    assert_equal 'material_alpha', error.payload['check']
    assert_in_delta 0.25, error.payload['expected'], 1e-9
    assert_in_delta 1.0, error.payload['actual'], 1e-9
  end

  def test_material_update_verifies_the_renamed_target
    model.materials.add('Brick')

    result = @commands.execute('materials.update', 'name' => 'Brick', 'new_name' => 'Stone')
    present = result['verification']['checks'].find { |check| check['check'] == 'material_present' }

    assert_equal 'Stone', present['expected']
    assert_equal 'Stone', present['actual']
  end

  def test_material_remove_verifies_absence
    model.materials.add('Brick')

    result = @commands.execute('materials.remove', 'name' => 'Brick')
    absent = result['verification']['checks'].find { |check| check['check'] == 'material_absent' }

    assert_equal false, absent['expected']
    assert_equal false, absent['actual']
  end

  def test_scene_lifecycle_is_verified
    @commands.execute('scenes.create', 'name' => 'Shot 1', 'description' => 'wide')
    update = @commands.execute('scenes.update', 'name' => 'Shot 1', 'new_name' => 'Shot 2')
    assert_equal 'Shot 2', update.dig('verification', 'checks')
                                 .find { |check| check['check'] == 'scene_present' }['actual']

    removal = @commands.execute('scenes.remove', 'name' => 'Shot 2')
    absent = removal.dig('verification', 'checks').find { |check| check['check'] == 'scene_absent' }
    assert_equal false, absent['actual']
  end

  def test_scene_update_rejects_a_rename_that_did_not_apply
    model.pages.add('Shot 1')
    model.pages.define_singleton_method(:add) { |name| Sketchup::Page.new(name) }
    page = model.pages.first
    page.define_singleton_method(:name=) { |_value| nil }

    error = assert_raises(DccMcp::SketchupAdapter::VerificationFailure) do
      @commands.execute('scenes.update', 'name' => 'Shot 1', 'new_name' => 'Shot 2')
    end

    assert_equal 'scene_present', error.payload['check']
    assert_equal 'Shot 2', error.payload['expected']
    assert_nil error.payload['actual']
  end

  def test_tag_lifecycle_is_verified
    @commands.execute('tags.create', 'name' => 'Walls', 'visible' => false)
    update = @commands.execute('tags.list', {})
    assert_includes update['tags'].map { |tag| tag['name'] }, 'Walls'

    removal = @commands.execute('tags.remove', 'name' => 'Walls')
    absent = removal.dig('verification', 'checks').find { |check| check['check'] == 'tag_absent' }
    assert_equal false, absent['actual']
  end

  def test_tag_remove_rejects_a_tag_that_survived
    model.layers.add('Walls')
    model.layers.define_singleton_method(:remove) { |_layer| true }

    error = assert_raises(DccMcp::SketchupAdapter::VerificationFailure) do
      @commands.execute('tags.remove', 'name' => 'Walls')
    end

    assert_equal 'tag_absent', error.payload['check']
    assert_equal true, error.payload['actual']
  end

  def test_assign_tag_verifies_the_entity_moved
    group = model.entities.add_group
    model.layers.add('Walls')

    result = @commands.execute('tags.assign', 'entity_id' => group.persistent_id, 'tag' => 'Walls')
    assigned = result.dig('verification', 'checks').find { |check| check['check'] == 'entity_tag' }

    assert_equal 'Walls', assigned['expected']
    assert_equal 'Walls', assigned['actual']
  end

  def test_save_model_verifies_the_file_and_the_modified_flag
    Dir.mktmpdir do |directory|
      path = File.join(directory, 'model.skp')

      result = @commands.execute('model.save', 'path' => path)
      checks = result['verification']['checks'].map { |check| check['check'] }

      assert_includes checks, 'file_exists'
      assert_includes checks, 'file_non_empty'
      assert_includes checks, 'model_not_modified'
      assert File.file?(path)
    end
  end

  def test_save_copy_verifies_the_copy_exists
    Dir.mktmpdir do |directory|
      path = File.join(directory, 'copy.skp')

      result = @commands.execute('model.save_copy', 'path' => path)

      assert_equal true, result.dig('verification', 'verified')
      assert File.file?(path)
    end
  end

  def test_export_verifies_the_output_file
    Dir.mktmpdir do |directory|
      path = File.join(directory, 'scene.glb')

      result = @commands.execute('model.export', 'path' => path)

      assert_equal true, result.dig('verification', 'verified')
      assert File.file?(path)
    end
  end

  def test_export_rejects_a_successful_call_that_wrote_nothing
    Dir.mktmpdir do |directory|
      path = File.join(directory, 'scene.glb')
      model.define_singleton_method(:export) { |_target, _options = nil| true }

      error = assert_raises(DccMcp::SketchupAdapter::VerificationFailure) do
        @commands.execute('model.export', 'path' => path)
      end

      assert_equal 'file_exists', error.payload['check']
      assert_equal true, error.payload['expected']
      assert_equal false, error.payload['actual']
    end
  end

  def test_import_verifies_geometry_was_not_lost
    Dir.mktmpdir do |directory|
      path = File.join(directory, 'source.dae')
      File.write(path, '<COLLADA/>')

      result = @commands.execute('model.import', 'path' => path)
      checks = result['verification']['checks'].map { |check| check['check'] }

      assert_includes checks, 'root_entity_count_not_decreased'
      assert_includes checks, 'source_file_readable'
    end
  end

  # --- the contract itself -----------------------------------------------

  def test_every_mutating_command_returns_a_verified_block
    mutating = %w[
      model.save_copy model.import model.export
      geometry.add_box geometry.add_cylinder geometry.group
      entity.rename entity.erase entity.select
      materials.create materials.remove materials.assign
      scenes.create scenes.remove
      tags.create tags.remove
    ]

    Dir.mktmpdir do |directory|
      # model.save_copy / export need a writable target; import needs a source.
      File.write(File.join(directory, 'source.dae'), '<COLLADA/>')
      model.entities.add_group
      model.materials.add('Brick')
      model.pages.add('Shot 1')
      model.layers.add('Walls')

      mutating.each do |name|
        params = case name
                 when 'model.save_copy' then { 'path' => File.join(directory, 'copy.skp') }
                 when 'model.export' then { 'path' => File.join(directory, 'scene.glb') }
                 when 'model.import' then { 'path' => File.join(directory, 'source.dae') }
                 when 'geometry.add_box' then box_params
                 when 'geometry.add_cylinder' then { 'radius' => 0.5, 'height' => 2.0 }
                 when 'geometry.group' then { 'entity_ids' => [model.entities.first.persistent_id] }
                 when 'entity.rename' then { 'entity_id' => model.entities.first.persistent_id, 'name' => 'Wall' }
                 when 'entity.erase', 'entity.select' then { 'entity_ids' => [model.entities.first.persistent_id] }
                 when 'materials.create' then { 'name' => 'Stone' }
                 when 'materials.remove' then { 'name' => 'Stone' }
                 when 'materials.assign' then { 'entity_id' => model.entities.first.persistent_id, 'material' => 'Brick' }
                 when 'scenes.create' then { 'name' => 'Shot 2' }
                 when 'scenes.remove' then { 'name' => 'Shot 1' }
                 when 'tags.create' then { 'name' => 'Doors' }
                 when 'tags.remove' then { 'name' => 'Walls' }
                 else {}
                 end

        result = @commands.execute(name, params)
        assert_equal true, result.dig('verification', 'verified'), "#{name} returned no verified read-back"
        refute_empty result.dig('verification', 'checks'), "#{name} verified with no checks"
        assert_equal name, result.dig('verification', 'tool')
      end
    end
  end

  def test_read_only_commands_carry_no_verification_block
    %w[diagnostics.ping model.inspect model.list_entities model.quantity_takeoff
       model.validate materials.list scenes.list tags.list].each do |name|
      result = @commands.execute(name, {})

      refute_includes result.keys, 'verification'
    end
  end

  # --- quantity takeoff --------------------------------------------------

  def square_points(side = 1.0)
    [
      Geom::Point3d.new(0, 0, 0),
      Geom::Point3d.new(side, 0, 0),
      Geom::Point3d.new(side, side, 0),
      Geom::Point3d.new(0, side, 0)
    ]
  end

  def tag(name)
    layer = Sketchup::Layer.new(name)
    model.layers.add_existing(layer)
    layer
  end

  def material(name)
    model.materials.add(name)
  end

  def test_quantity_takeoff_groups_by_tag_and_converts_units
    walls = tag('Walls')
    model.entities.add_drawable_face(square_points, layer: walls)
    model.entities.add_drawable_edge(12.0, layer: walls)

    result = @commands.execute('model.quantity_takeoff', 'unit' => 'meters')

    assert_equal 'quantity-takeoff-v10', result['rule_version']
    assert_equal 'm2', result['area_unit']
    assert_equal 'm3', result['volume_unit']
    assert_equal 'm', result['length_unit']
    assert_equal 'degrees', result['angle_unit']
    assert_equal false, result['truncated']
    row = result['rows'].fetch(0)
    assert_equal 'Walls', row['tag']
    assert_in_delta 0.000_645_16, row['face_area'], 0.000_000_01
    assert_equal 1, row['face_count']
    assert_in_delta 0.3048, row['edge_length'], 0.000_001
    assert_equal 'direct', row['tag_source']
  end

  def test_quantity_takeoff_inherits_tag_and_material_from_parent_group
    structure = tag('Structure')
    brick = material('Brick')
    group = model.entities.add_group
    group.layer = structure
    group.material = brick
    group.entities.add_drawable_face(square_points)

    result = @commands.execute(
      'model.quantity_takeoff',
      'group_by' => 'tag+material', 'unit' => 'meters'
    )

    row = result['rows'].fetch(0)
    assert_equal 'Structure', row['tag']
    assert_equal 'Brick', row['material']
    assert_in_delta 0.000_645_16, row['face_area'], 0.000_000_01
    assert_equal 'inherited', row['tag_source']
    assert_equal 'inherited', row['material_source']
  end

  def test_quantity_takeoff_is_repeatable_and_read_only
    model.entities.add_drawable_face(square_points)
    before = [model.commits, model.aborts, model.entities.length, model.modified]

    first = @commands.execute('model.quantity_takeoff', {})
    second = @commands.execute('model.quantity_takeoff', {})

    assert_equal first, second
    assert_equal before, [model.commits, model.aborts, model.entities.length, model.modified]
  end

  def test_quantity_takeoff_filters_and_selection
    walls = tag('Walls')
    floor = tag('Floor')
    model.entities.add_drawable_face(square_points, layer: walls)
    model.entities.add_drawable_face(square_points, layer: floor)

    filtered = @commands.execute(
      'model.quantity_takeoff', 'filters' => { 'tag' => ['Floor'] }
    )
    assert_equal 1, filtered['row_count']
    assert_equal 'Floor', filtered['rows'][0]['tag']

    group = model.entities.add_group
    group.layer = walls
    selected = @commands.execute(
      'model.quantity_takeoff', 'selection_ids' => [group.persistent_id]
    )
    assert_equal 'selection', selected['scope']
    assert_equal 0, selected['row_count']
  end

  def test_quantity_takeoff_rejects_bad_parameters
    assert_raises(ArgumentError) do
      @commands.execute('model.quantity_takeoff', 'group_by' => 'colour')
    end
    assert_raises(ArgumentError) do
      @commands.execute('model.quantity_takeoff', 'unit' => 'parsecs')
    end
    assert_raises(ArgumentError) do
      @commands.execute('model.quantity_takeoff', 'selection_ids' => [])
    end
    assert_raises(ArgumentError) do
      @commands.execute('model.quantity_takeoff', 'filters' => { 'kind' => ['Wall'] })
    end
  end

  def test_quantity_takeoff_reports_truncation_within_bounds
    502.times { model.entities.add_drawable_edge(1.0) }

    result = @commands.execute('model.quantity_takeoff', {})

    assert_equal true, result['truncated']
    assert_operator result['entity_count'], :<=, 500
    assert_operator result['rows'].length, :<=, 200
  end

  def test_quantity_takeoff_measures_closed_shell_volume
    group = model.entities.add_group
    side = 1.0 / 0.0254 # one inch-side cube in inches => 1 m3
    points = [
      [0, 0, 0], [side, 0, 0], [side, side, 0], [0, side, 0],
      [0, 0, side], [side, 0, side], [side, side, side], [0, side, side]
    ].map { |coords| Geom::Point3d.new(*coords) }
    cube_faces = [
      [0, 1, 2, 3], [4, 7, 6, 5], [0, 4, 5, 1],
      [1, 5, 6, 2], [2, 6, 7, 3], [3, 7, 4, 0]
    ]
    cube_faces.each { |indices| group.entities.add_drawable_face(indices.map { |i| points[i] }) }

    result = @commands.execute('model.quantity_takeoff', 'unit' => 'meters')

    row = result['rows'].fetch(0)
    assert_in_delta 1.0, row['solid_volume'], 0.000_001
  end

  # Regression: an unmarked face (default layer) inside a tagged group must be
  # found by filters.tag: [group_tag], and a row with both direct and inherited
  # contributions records both sources.
  def test_quantity_takeoff_default_tag_face_inherits_parent_tag
    walls = tag('Walls')
    group = model.entities.add_group
    group.layer = walls
    group.entities.add_drawable_face(square_points)
    model.entities.add_drawable_face(square_points, layer: walls)

    filtered = @commands.execute(
      'model.quantity_takeoff', 'filters' => { 'tag' => ['Walls'] }
    )
    assert_equal 1, filtered['row_count']
    assert_equal 2, filtered['rows'][0]['face_count']
    assert_equal %w[direct inherited], filtered['rows'][0]['tag_sources'].sort
    assert_equal 'mixed', filtered['rows'][0]['tag_source']
  end

  # Regression: component-instance transforms accumulate into geometry.
  # A 2x instance scales a 1-square-inch face to 4 in2 and a 1-inch edge to 2 in.
  def test_quantity_takeoff_applies_instance_transform_to_area_and_length
    definition = FakeGroup.new
    definition.entities.add_drawable_face(square_points)
    definition.entities.add_drawable_edge(1.0)
    instance = model.entities.add_component_instance(
      definition, transformation: Geom::ScaleTransform.new(2.0, 2.0, 2.0)
    )

    result = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')
    row = result['rows'].fetch(0)
    assert_equal 1, row['component_instances']
    assert_in_delta 4.0, row['face_area'], 1e-9
    assert_in_delta 2.0, row['edge_length'], 1e-9
    assert_equal instance.persistent_id, row['contributors'][0]['persistent_id']
  end

  # Regression: a closed component instance contributes its solid volume, and
  # repeated/mirrored instances count positively.
  def test_quantity_takeoff_measures_closed_component_instance_volume
    definition = FakeGroup.new
    side = 1.0
    points = [
      [0, 0, 0], [side, 0, 0], [side, side, 0], [0, side, 0],
      [0, 0, side], [side, 0, side], [side, side, side], [0, side, side]
    ].map { |coords| Geom::Point3d.new(*coords) }
    cube_faces = [
      [0, 1, 2, 3], [4, 7, 6, 5], [0, 4, 5, 1],
      [1, 5, 6, 2], [2, 6, 7, 3], [3, 7, 4, 0]
    ]
    cube_faces.each { |indices| definition.entities.add_drawable_face(indices.map { |i| points[i] }) }
    model.entities.add_component_instance(
      definition, transformation: Geom::ScaleTransform.new(-1.0, 1.0, 1.0)
    )

    result = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')
    row = result['rows'].fetch(0)
    assert_in_delta 1.0, row['solid_volume'], 1e-9
    assert_equal 1, row['component_instances']
  end

  # Regression: openings at or above min_opening_area are deducted from face
  # area; smaller holes are ignored, and the rule is echoed on the result.
  def test_quantity_takeoff_deducts_openings_above_threshold
    outer = square_points(4.0)
    small = square_points(0.5).map { |p| Geom::Point3d.new(p.x + 1.0, p.y + 1.0, 0) }
    large = square_points(2.0).map { |p| Geom::Point3d.new(p.x + 1.0, p.y + 1.0, 0) }
    model.entities.add_drawable_face(outer, inner_loops: [small, large])

    result = @commands.execute(
      'model.quantity_takeoff', 'unit' => 'inches', 'min_opening_area' => 1.0
    )
    row = result['rows'].fetch(0)
    # 4^2 - 2^2 = 12 square inches; the 0.25 square inch hole is ignored.
    assert_in_delta 12.0, row['face_area'], 1e-9
    assert_equal 1.0, result['min_opening_area']
    assert_equal 'in2', result['opening_unit']
  end

  # Regression: hitting the traversal depth cap reports a stop reason instead
  # of silently dropping the deep geometry.
  def test_quantity_takeoff_reports_depth_limit
    current = model.entities
    66.times do
      group = current.add_group
      current = group.entities
    end
    current.add_drawable_edge(1.0)

    result = @commands.execute('model.quantity_takeoff', {})
    assert_includes result['stop_reasons'], 'max_depth'
    assert_equal true, result['truncated']
  end

  # Regression: a selected leaf keeps its container tag/material through the
  # parent path, so a selection-scoped takeoff still groups it correctly.
  def test_quantity_takeoff_selected_leaf_keeps_inherited_context
    structure = tag('Structure')
    brick = material('Brick')
    group = model.entities.add_group
    group.layer = structure
    group.material = brick
    face = group.entities.add_drawable_face(square_points)
    model.register(face)

    result = @commands.execute(
      'model.quantity_takeoff',
      'selection_ids' => [face.persistent_id], 'group_by' => 'tag+material'
    )
    row = result['rows'].fetch(0)
    assert_equal 'Structure', row['tag']
    assert_equal 'Brick', row['material']
    assert_equal 'inherited', row['tag_source']
    assert_equal 'inherited', row['material_source']
  end

  # Regression: a deadline expiring mid-traversal fails loudly rather than
  # returning a partial takeoff. A deterministic clock drives the check, so the
  # assertion does not depend on host speed or Ruby version (a 2 ms real-clock
  # budget passed on Windows but expired too slowly on Linux Ruby 2.7).
  def test_quantity_takeoff_deadline_fails_instead_of_partial_result
    500.times { model.entities.add_drawable_edge(1.0) }
    commands = @commands
    deadline = (Time.now.to_f * 1000).to_i + 60_000
    commands.define_singleton_method(:takeoff_now_ms) { deadline }
    error = assert_raises(RuntimeError) do
      commands.execute(
        'model.quantity_takeoff', '_dcc_mcp_deadline_unix_ms' => deadline
      )
    end
    assert_equal 'SketchUp quantity takeoff exceeded its deadline', error.message
  end

  # Re-review regression: a vertical (YZ) face has real 3D area. A shoelace
  # in the XY plane alone reports zero for walls.
  def test_quantity_takeoff_measures_vertical_face_area
    model.entities.add_drawable_face(
      [Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(0, 1, 0),
       Geom::Point3d.new(0, 1, 1), Geom::Point3d.new(0, 0, 1)]
    )
    row = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')['rows'].fetch(0)
    assert_in_delta 1.0, row['face_area'], 1e-9
  end

  # Re-review regression: non-uniform instance scale must use the real 3D
  # transform, not a geometric-mean scalar. A 2x X-only instance turns a 1 in2
  # XY face into 2 in2 and a 1 in X-directed edge into 2 in.
  def test_quantity_takeoff_applies_non_uniform_instance_scale
    definition = FakeGroup.new
    definition.entities.add_drawable_face(square_points)
    definition.entities.add_drawable_edge(
      1.0, start: Geom::Point3d.new(0, 0, 0), end_point: Geom::Point3d.new(1, 0, 0)
    )
    model.entities.add_component_instance(
      definition, transformation: Geom::ScaleTransform.new(2.0, 1.0, 1.0)
    )
    row = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')['rows'].fetch(0)
    assert_in_delta 2.0, row['face_area'], 1e-9
    assert_in_delta 2.0, row['edge_length'], 1e-9
  end

  # Re-review regression: a plain group's own transform scales its geometry.
  def test_quantity_takeoff_applies_group_transform_to_area
    group = model.entities.add_group
    group.instance_variable_set(:@transformation, Geom::ScaleTransform.new(2.0, 2.0, 2.0))
    def group.transformation
      @transformation
    end
    group.entities.add_drawable_face(square_points)
    row = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')['rows'].fetch(0)
    assert_in_delta 4.0, row['face_area'], 1e-9
  end

  # Re-review regression: a closed component instance's volume scales with its
  # own transform; a 2x cube is 8 in3, not 1 in3.
  def test_quantity_takeoff_scales_component_instance_volume
    definition = FakeGroup.new
    side = 1.0
    points = [
      [0, 0, 0], [side, 0, 0], [side, side, 0], [0, side, 0],
      [0, 0, side], [side, 0, side], [side, side, side], [0, side, side]
    ].map { |coords| Geom::Point3d.new(*coords) }
    [[0, 1, 2, 3], [4, 7, 6, 5], [0, 4, 5, 1],
     [1, 5, 6, 2], [2, 6, 7, 3], [3, 7, 4, 0]].each do |indices|
      definition.entities.add_drawable_face(indices.map { |i| points[i] })
    end
    model.entities.add_component_instance(
      definition, transformation: Geom::ScaleTransform.new(2.0, 2.0, 2.0)
    )
    row = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')['rows'].fetch(0)
    assert_in_delta 8.0, row['solid_volume'], 1e-9
  end

  # Re-review regression: a 4x4x1 prism with a 2x2 through-hole is 12 in3.
  # The shell measure iterates every loop of every face, with inner loops
  # subtracting, so the shaft is removed from the solid volume.
  def test_quantity_takeoff_measures_through_hole_volume
    group = model.entities.add_group
    points = [
      [0, 0, 0], [4, 0, 0], [4, 4, 0], [0, 4, 0],
      [0, 0, 1], [4, 0, 1], [4, 4, 1], [0, 4, 1],
      [1, 1, 0], [3, 1, 0], [3, 3, 0], [1, 3, 0],
      [1, 1, 1], [3, 1, 1], [3, 3, 1], [1, 3, 1]
    ].map { |coords| Geom::Point3d.new(*coords) }
    faces = [
      [0, 3, 2, 1], [8, 9, 10, 11],       # bottom outer and hole
      [4, 5, 6, 7], [15, 14, 13, 12],     # top outer and hole
      [0, 1, 5, 4], [1, 2, 6, 5], [2, 3, 7, 6], [3, 0, 4, 7], # outer walls
      [8, 11, 15, 12], [9, 8, 12, 13], [10, 9, 13, 14], [11, 10, 14, 15]
    ]                                      # inner shaft walls
    faces.each { |indices| group.entities.add_drawable_face(indices.map { |i| points[i] }) }
    row = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')['rows'].fetch(0)
    assert_in_delta 12.0, row['solid_volume'], 1e-9
  end

  # Re-review regression: selecting a container and one of its descendants
  # must not measure the descendant twice.
  def test_quantity_takeoff_deduplicates_nested_selection
    group = model.entities.add_group
    face = group.entities.add_drawable_face(square_points)
    model.register(face)
    row = @commands.execute(
      'model.quantity_takeoff',
      'unit' => 'inches', 'selection_ids' => [group.persistent_id, face.persistent_id]
    )['rows'].fetch(0)
    assert_equal 1, row['face_count']
    assert_in_delta 1.0, row['face_area'], 1e-9
  end

  # Re-review regression: a deadline expiring during the final entity's
  # shell/loop work must fail deterministically. A deterministic clock that
  # advances after the first read proves the mid-loop and pre-return checks
  # fire, so the result never depends on host speed or Ruby version.
  def test_quantity_takeoff_deadline_fails_during_last_entity_deterministically
    model.entities.add_drawable_face(square_points)
    commands = @commands
    clock = [0]
    commands.define_singleton_method(:takeoff_now_ms) { clock[0] }
    # Advance past the deadline on every check after the start check in
    # execute() (which reads the real clock before our fake takes over).
    checks = [0]
    commands.define_singleton_method(:takeoff_check_deadline!) do
      deadline = instance_variable_get(:@takeoff_deadline)
      return unless deadline

      checks[0] += 1
      clock[0] = deadline if checks[0] >= 1
      raise 'SketchUp quantity takeoff exceeded its deadline' if clock[0] >= deadline
    end

    assert_raises(RuntimeError) do
      commands.execute(
        'model.quantity_takeoff',
        'unit' => 'inches',
        '_dcc_mcp_deadline_unix_ms' => (Time.now.to_f * 1000).to_i + 60_000
      )
    end
    assert_operator checks[0], :>=, 1
  end

  # --- host-contract regressions -----------------------------------------

  # Host-shaped Edge#start/#end return a Sketchup::Vertex whose coordinates
  # live on #position. An X-only scale must leave a Y-directed edge at 1 in.
  def test_quantity_takeoff_vertex_endpoints_use_unscaled_axis
    definition = FakeGroup.new
    edge = definition.entities.add_drawable_edge(
      1.0, start: Geom::Point3d.new(0, 0, 0), end_point: Geom::Point3d.new(0, 1, 0)
    )
    edge.define_singleton_method(:start) { Sketchup::Vertex.new(Geom::Point3d.new(0, 0, 0)) }
    edge.define_singleton_method(:end) { Sketchup::Vertex.new(Geom::Point3d.new(0, 1, 0)) }
    model.entities.add_component_instance(
      definition, transformation: Geom::ScaleTransform.new(2.0, 1.0, 1.0)
    )
    row = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')['rows'].fetch(0)
    assert_in_delta 1.0, row['edge_length'], 1e-9
  end

  # Selecting a leaf by persistent id inside a component definition must
  # resolve through the placing instance: 2x scale -> 4 in2 and the Walls tag.
  def test_quantity_takeoff_definition_child_keeps_instance_scale_and_tag
    square = [
      Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(1, 0, 0),
      Geom::Point3d.new(1, 1, 0), Geom::Point3d.new(0, 1, 0)
    ]
    definition = FakeGroup.new
    definition.layer = Sketchup::Layer.new('Walls')
    face = definition.entities.add_drawable_face(square)
    face.parent = definition
    model.register(face)
    instance = model.entities.add_component_instance(
      definition, transformation: Geom::ScaleTransform.new(2.0, 2.0, 1.0)
    )
    model.register(instance)

    result = @commands.execute(
      'model.quantity_takeoff', 'unit' => 'inches', 'selection_ids' => [face.persistent_id]
    )
    row = result['rows'].fetch(0)
    assert_in_delta 4.0, row['face_area'], 1e-9
    assert_equal 'Walls', row['tag']

    both = @commands.execute(
      'model.quantity_takeoff',
      'unit' => 'inches', 'selection_ids' => [instance.persistent_id, face.persistent_id]
    )
    # The explicitly selected child is measured exactly once even when its
    # ancestor instance is also selected and traversed; its full instance path
    # is de-duplicated across the two entries, not lost when the shared budget
    # cuts the ancestor's child enumeration short.
    assert_equal 1, both['rows'].sum { |row| row['face_count'] }
    assert_in_delta 4.0, both['rows'].sum { |row| row['face_area'] }, 1e-9
  end

  # Inner-loop winding must not affect a closed shell's volume: 4x4x1 prism
  # with a 2x2 through-hole is 12 in3 whether openings wind with or against
  # their face's outer loop.
  def test_quantity_takeoff_through_hole_volume_needs_no_winding_assumption
    group = model.entities.add_group
    points = [
      [0, 0, 0], [4, 0, 0], [4, 4, 0], [0, 4, 0],
      [0, 0, 1], [4, 0, 1], [4, 4, 1], [0, 4, 1],
      [1, 1, 0], [3, 1, 0], [3, 3, 0], [1, 3, 0],
      [1, 1, 1], [3, 1, 1], [3, 3, 1], [1, 3, 1]
    ].map { |coords| Geom::Point3d.new(*coords) }
    faces = [
      [[0, 3, 2, 1], [[8, 9, 10, 11]]],
      [[4, 5, 6, 7], [[12, 15, 14, 13]]],
      [[0, 1, 5, 4], []], [[1, 2, 6, 5], []], [[2, 3, 7, 6], []], [[3, 0, 4, 7], []],
      [[8, 12, 13, 9], []], [[9, 13, 14, 10], []],
      [[10, 14, 15, 11], []], [[11, 15, 12, 8], []]
    ]
    faces.each do |outer, inners|
      group.entities.add_drawable_face(
        outer.map { |i| points[i] }, inner_loops: inners.map { |indices| indices.map { |i| points[i] } }
      )
    end
    row = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')['rows'].fetch(0)
    assert_in_delta 12.0, row['solid_volume'], 1e-9
  end

  # A loop above the vertex budget must not be silently approximated. The
  # result is flagged truncated and cannot be mistaken for a complete area.
  def test_quantity_takeoff_oversized_loop_is_flagged_truncated
    count = 300
    polygon = (0...count).map do |index|
      angle = 2 * Math::PI * index / count
      Geom::Point3d.new(Math.cos(angle), Math.sin(angle), 0)
    end
    model.entities.add_drawable_face(polygon)
    result = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')
    assert_equal true, result['truncated']
    assert_includes result['stop_reasons'], 'max_loop_vertices'
    assert_equal 0.0, result['rows'].fetch(0)['face_area']
  end

  # Face#loops does not guarantee the outer loop is first. Reversed order must
  # still subtract the opening from face area.
  def test_quantity_takeoff_reordered_loops_still_deduct_openings
    face = model.entities.add_drawable_face(
      [
        Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(4, 0, 0),
        Geom::Point3d.new(4, 4, 0), Geom::Point3d.new(0, 4, 0)
      ],
      inner_loops: [[
        Geom::Point3d.new(1, 1, 0), Geom::Point3d.new(3, 1, 0),
        Geom::Point3d.new(3, 3, 0), Geom::Point3d.new(1, 3, 0)
      ]]
    )
    face.define_singleton_method(:loops) { [@loops.last, @loops.first] }
    row = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')['rows'].fetch(0)
    assert_in_delta 12.0, row['face_area'], 1e-9
  end

  # A row whose contributor list is capped must be marked so a caller does not
  # read a short list as the complete set of contributors.
  def test_quantity_takeoff_flags_capped_contributors
    group = model.entities.add_group
    30.times { group.entities.add_drawable_edge(1.0) }
    row = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')['rows'].fetch(0)
    assert_equal DccMcp::SketchupAdapter::Commands::MAX_TAKEOFF_CONTRIBUTORS,
                 row['contributors'].length
    assert_equal true, row['contributors_truncated']
  end

  # A component instance contributes both an instance count and a closed-shell
  # volume. Its persistent id must appear once in the contributor summary, and
  # the row entity count must match the distinct contributors.
  def test_quantity_takeoff_closed_component_counts_entity_once
    side = 1.0
    points = [
      [0, 0, 0], [side, 0, 0], [side, side, 0], [0, side, 0],
      [0, 0, side], [side, 0, side], [side, side, side], [0, side, side]
    ].map { |coords| Geom::Point3d.new(*coords) }
    definition = FakeGroup.new
    [[0, 1, 2, 3], [4, 7, 6, 5], [0, 4, 5, 1],
     [1, 5, 6, 2], [2, 6, 7, 3], [3, 7, 4, 0]].each do |indices|
      definition.entities.add_drawable_face(indices.map { |i| points[i] })
    end
    instance = model.entities.add_component_instance(
      definition, transformation: Geom::ScaleTransform.new(2.0, 2.0, 2.0)
    )
    row = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')['rows'].fetch(0)
    contributors = row['contributors'].map { |item| item['persistent_id'] }
    assert_equal contributors.length, contributors.uniq.length
    assert_equal 1, contributors.count(instance.persistent_id)
    assert_equal contributors.length, row['entity_count']
    assert_in_delta 8.0, row['solid_volume'], 1e-9
  end

  # Fourth re-review: a leaf face inside two nested component definitions,
  # each placed more than once, must resolve through every placing instance.
  # Selecting the leaf alone yields one row per outer placement with that
  # instance's scale and tag; selecting both outer instances together with
  # the leaf must not add an extra untagged 1 in2 row.
  def test_quantity_takeoff_resolves_double_nested_instance_paths
    inner = FakeGroup.new
    face = inner.entities.add_drawable_face(square_points)
    face.parent = inner
    model.register(face)

    outer = FakeGroup.new
    inner_instance = outer.entities.add_component_instance(
      inner, transformation: Geom::ScaleTransform.new(2.0, 2.0, 1.0)
    )
    model.register(inner_instance)

    first = model.entities.add_component_instance(
      outer, transformation: Geom::ScaleTransform.new(2.0, 2.0, 1.0)
    )
    first.layer = Sketchup::Layer.new('Walls A')
    model.register(first)
    second = model.entities.add_component_instance(
      outer, transformation: Geom::ScaleTransform.new(3.0, 3.0, 1.0)
    )
    second.layer = Sketchup::Layer.new('Walls B')
    model.register(second)

    leaf = @commands.execute(
      'model.quantity_takeoff', 'unit' => 'inches', 'selection_ids' => [face.persistent_id]
    )['rows']
    assert_equal 2, leaf.length
    a = leaf.find { |row| row['tag'] == 'Walls A' }
    b = leaf.find { |row| row['tag'] == 'Walls B' }
    assert_in_delta 16.0, a['face_area'], 1e-9
    assert_equal 1, a['face_count']
    assert_in_delta 36.0, b['face_area'], 1e-9
    assert_equal 1, b['face_count']

    mixed = @commands.execute(
      'model.quantity_takeoff',
      'unit' => 'inches',
      'selection_ids' => [first.persistent_id, second.persistent_id, face.persistent_id]
    )['rows']
    assert_equal 2, mixed.length
    assert_nil mixed.find { |row| row['tag'] == 'Untagged' }
    assert_in_delta 16.0, mixed.find { |row| row['tag'] == 'Walls A' }['face_area'], 1e-9
    assert_in_delta 36.0, mixed.find { |row| row['tag'] == 'Walls B' }['face_area'], 1e-9
  end

  # Fourth re-review: the entity budget must bound actual host enumeration,
  # not just the count of visited entities. Instrument the root collection's
  # each so we can assert it never yields more than the cap plus one sentinel.
  def test_quantity_takeoff_budget_bounds_root_enumeration
    2000.times { model.entities.add_drawable_edge(1.0) }
    yielded = 0
    model.entities.define_singleton_method(:each) do |&block|
      @values.each do |item|
        yielded += 1
        break if yielded > DccMcp::SketchupAdapter::Commands::MAX_TAKEOFF_IDS + 1

        block.call(item)
      end
    end

    result = @commands.execute('model.quantity_takeoff', {})
    assert_equal true, result['truncated']
    assert_includes result['stop_reasons'], 'max_entities'
    assert_operator result['entity_count'], :<=, 500
    assert_operator yielded, :<=, 501
  end

  # Fifth re-review: a selected leaf placed through multiple instances across
  # multiple outer placements produces a product of paths. Each expansion
  # branch may be small, but their combined total must honour the shared entity
  # budget and report truncation instead of silently counting only the first
  # 500 paths. Two inner placements x 300 outer placements = 600 paths.
  def test_quantity_takeoff_shared_budget_flags_combined_branch_overflow
    inner = FakeGroup.new
    face = inner.entities.add_drawable_face(square_points)
    face.parent = inner
    model.register(face)

    outer = FakeGroup.new
    2.times { outer.entities.add_component_instance(inner) }
    300.times { model.entities.add_component_instance(outer) }

    result = @commands.execute(
      'model.quantity_takeoff', 'unit' => 'inches', 'selection_ids' => [face.persistent_id]
    )
    assert_equal true, result['truncated']
    assert_includes result['stop_reasons'], 'max_entities'
    assert_operator result['entity_count'], :<=, DccMcp::SketchupAdapter::Commands::MAX_TAKEOFF_IDS
  end

  # Fifth re-review: an instance path deeper than the expansion limit cannot
  # carry its outer transforms and tags, so it must be discarded with a
  # max_depth stop reason rather than measured as an untagged, unscaled face.
  def test_quantity_takeoff_rejects_overdeep_selected_instance_path
    leaf_def = FakeGroup.new
    face = leaf_def.entities.add_drawable_face(square_points)
    face.parent = leaf_def
    model.register(face)

    current = leaf_def
    (DccMcp::SketchupAdapter::Commands::MAX_TAKEOFF_DEPTH + 2).times do
      outer = FakeGroup.new
      outer.entities.add_component_instance(current)
      current = outer
    end
    instance = model.entities.add_component_instance(current)
    instance.layer = Sketchup::Layer.new('Outer')
    model.register(instance)

    result = @commands.execute(
      'model.quantity_takeoff', 'unit' => 'inches', 'selection_ids' => [face.persistent_id]
    )
    assert_equal true, result['truncated']
    assert_includes result['stop_reasons'], 'max_depth'
    assert_nil result['rows'].find { |row| row['tag'] == 'Untagged' && row['face_count'] > 0 }
  end

  # Fifth re-review: the entity budget must be shared across every collection,
  # not reset per collection. A chain of groups whose child collections each
  # hold many entities must stop once the cumulative budget is spent, instead
  # of enumerating thousands of items while reporting only 500.
  def test_quantity_takeoff_shares_budget_across_child_collections
    root = model.entities.add_group
    yielded = 0
    instrument = lambda do |collection|
      collection.define_singleton_method(:each) do |&block|
        @values.each do |item|
          yielded += 1
          block.call(item)
        end
      end
    end
    instrument.call(root.entities)
    current = root
    8.times do
      child = current.entities.add_group
      instrument.call(child.entities)
      600.times { child.entities.add_drawable_edge(1.0) }
      current = child
    end

    # A non-matching filter skips geometry reads so the counter reflects
    # traversal enumeration only, not the separate shell-face cap.
    result = @commands.execute(
      'model.quantity_takeoff', 'filters' => { 'tag' => ['NoSuchTag'] }
    )
    assert_equal true, result['truncated']
    assert_includes result['stop_reasons'], 'max_entities'
    assert_operator yielded, :<=, DccMcp::SketchupAdapter::Commands::MAX_TAKEOFF_IDS + 1
  end

  # Sixth re-review: a closed shell's signed volume must not depend on the
  # winding of any single face. Reversing one face of a 1 in3 cube still yields
  # 1 in3 after the orientation walk realigns it with its neighbours; a pure
  # signed-fan sum would return about 0.333 in3.
  def test_quantity_takeoff_volume_survives_a_reversed_face
    group = model.entities.add_group
    # Centred cube so every face's tetrahedron fan has a non-zero signed
    # contribution: a single reversed face then drags a naive signed sum from
    # 1 in3 to roughly 0.667 in3.
    points = [
      [-0.5, -0.5, -0.5], [0.5, -0.5, -0.5], [0.5, 0.5, -0.5], [-0.5, 0.5, -0.5],
      [-0.5, -0.5, 0.5], [0.5, -0.5, 0.5], [0.5, 0.5, 0.5], [-0.5, 0.5, 0.5]
    ].map { |coords| Geom::Point3d.new(*coords) }
    faces = [
      [0, 1, 2, 3], [4, 7, 6, 5], [0, 4, 5, 1],
      [1, 5, 6, 2], [2, 6, 7, 3], [3, 7, 4, 0]
    ]
    faces.each_with_index do |indices, index|
      ordered = indices.map { |i| points[i] }
      ordered = ordered.reverse if index.zero?
      group.entities.add_drawable_face(ordered)
    end

    result = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')
    row = result['rows'].fetch(0)
    assert_in_delta 1.0, row['solid_volume'], 1e-9
    assert_equal false, result['truncated']
  end

  # Sixth re-review: a shell truncated at the face cap cannot be proven closed,
  # so its prefix must not be reported as a complete solid volume even when
  # those first faces happen to form a perfect cube.
  def test_quantity_takeoff_truncated_shell_contributes_no_volume
    group = model.entities.add_group
    points = [
      [0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 1, 0],
      [0, 0, 1], [1, 0, 1], [1, 1, 1], [0, 1, 1]
    ].map { |coords| Geom::Point3d.new(*coords) }
    cube = [
      [0, 1, 2, 3], [4, 7, 6, 5], [0, 4, 5, 1],
      [1, 5, 6, 2], [2, 6, 7, 3], [3, 7, 4, 0]
    ]
    cube.each { |indices| group.entities.add_drawable_face(indices.map { |i| points[i] }) }
    # Fill the remaining shell budget with edges (no loops, so they do not
    # affect the volume), then add a face beyond the cap that shares cube edges
    # and would make the whole shell non-manifold. The first capped prefix still
    # looks like a perfect cube and must not be trusted as a complete solid.
    (DccMcp::SketchupAdapter::Commands::MAX_TAKEOFF_SHELL_FACES - cube.length).times do
      group.entities.add_drawable_edge(1.0)
    end
    group.entities.add_drawable_face([points[0], points[1], points[2]])

    result = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')
    assert_includes result['stop_reasons'], 'max_shell_faces'
    assert_equal 0.0, result['rows'].fetch(0)['solid_volume']
  end

  # Sixth re-review: opening loops must be bounded while enumerating, before
  # their vertex coordinates are read. A face with more than the cap must be
  # flagged max_openings and contribute neither area nor volume.
  def test_quantity_takeoff_opening_enumeration_is_bounded
    outer = [[0, 0, 0], [4, 0, 0], [4, 4, 0], [0, 4, 0]].map do |coords|
      Geom::Point3d.new(*coords)
    end
    oversized = (DccMcp::SketchupAdapter::Commands::MAX_TAKEOFF_OPENINGS + 5).times.map do |index|
      offset = 0.01 * index
      [
        [offset, 1, 0], [offset + 0.005, 1, 0],
        [offset + 0.005, 2, 0], [offset, 2, 0]
      ].map { |coords| Geom::Point3d.new(*coords) }
    end
    face = model.entities.add_drawable_face(outer, inner_loops: oversized)

    vertices_read = 0
    loops = face.instance_variable_get(:@loops)
    loops.each do |loop|
      loop.instance_variable_get(:@vertices).each do |vertex|
        vertex.define_singleton_method(:position) do
          vertices_read += 1
          instance_variable_get(:@position)
        end
      end
    end

    result = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')
    assert_includes result['stop_reasons'], 'max_openings'
    assert_equal 0.0, result['rows'].fetch(0)['face_area']
    assert_operator vertices_read, :<, oversized.length * 4
  end

  # Sixth re-review: definition.instances returns a full host array, so the
  # placement enumeration must charge the shared budget per instance and stop
  # pulling once spent. A selected definition child placed 2,000 times must
  # enumerate at most the cap plus one sentinel, not copy all 2,000 placements.
  def test_quantity_takeoff_placement_enumeration_is_bounded
    leaf = FakeGroup.new
    face = leaf.entities.add_drawable_face(square_points)
    face.parent = leaf
    model.register(face)
    2000.times { model.entities.add_component_instance(leaf) }

    placements = leaf.instance_variable_get(:@instances)
    yielded = 0
    leaf.define_singleton_method(:instances) do
      collection = Object.new
      collection.define_singleton_method(:each) do |&block|
        placements.each do |placement|
          yielded += 1
          break if yielded > DccMcp::SketchupAdapter::Commands::MAX_TAKEOFF_IDS + 1

          block.call(placement)
        end
      end
      collection
    end

    result = @commands.execute(
      'model.quantity_takeoff', 'unit' => 'inches', 'selection_ids' => [face.persistent_id]
    )
    assert_equal true, result['truncated']
    assert_includes result['stop_reasons'], 'max_entities'
    assert_operator yielded, :<=, DccMcp::SketchupAdapter::Commands::MAX_TAKEOFF_IDS + 1
  end

  # Seventh re-review: resolving a selected definition child through its
  # placements must not charge the shared budget a second time for each
  # already-paid path. With 499 placements every occurrence fits the cap and
  # must be measured; the old double charge kept only one.
  def test_quantity_takeoff_keeps_resolved_paths_near_budget_limit
    leaf = FakeGroup.new
    face = leaf.entities.add_drawable_face(square_points)
    face.parent = leaf
    model.register(face)
    placements = 499
    placements.times { model.entities.add_component_instance(leaf) }

    result = @commands.execute(
      'model.quantity_takeoff', 'unit' => 'inches', 'selection_ids' => [face.persistent_id]
    )
    row = result['rows'].fetch(0)
    assert_equal placements, row['face_count']
    assert_in_delta placements, row['face_area'], 1e-9
    assert_equal false, result['truncated']
  end

  # Seventh re-review: independent closed solids in the same group must add
  # their volumes even when one is supplied with every face reversed. Taking
  # the sign of the first face of each connected component made the two
  # components cancel to ~0 in3.
  def test_quantity_takeoff_adds_independent_reversed_shells
    group = model.entities.add_group
    points = [
      [0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 1, 0],
      [0, 0, 1], [1, 0, 1], [1, 1, 1], [0, 1, 1]
    ].map { |coords| Geom::Point3d.new(*coords) }
    shifted = points.map { |point| Geom::Point3d.new(point.x + 5, point.y, point.z) }
    cube = [[0, 1, 2, 3], [4, 7, 6, 5], [0, 4, 5, 1],
            [1, 5, 6, 2], [2, 6, 7, 3], [3, 7, 4, 0]]
    cube.each { |indices| group.entities.add_drawable_face(indices.map { |i| points[i] }) }
    cube.each { |indices| group.entities.add_drawable_face(indices.map { |i| shifted[i] }.reverse) }

    row = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')['rows'].fetch(0)
    assert_in_delta 2.0, row['solid_volume'], 1e-9
  end

  # Seventh re-review: a genuine nested cavity must subtract from its solid,
  # even though both shells are closed and independently oriented.
  def test_quantity_takeoff_subtracts_nested_cavity_shell
    group = model.entities.add_group
    outer = (0..7).map do |index|
      coords = case index
               when 0 then [0, 0, 0]
               when 1 then [4, 0, 0]
               when 2 then [4, 4, 0]
               when 3 then [0, 4, 0]
               when 4 then [0, 0, 4]
               when 5 then [4, 0, 4]
               when 6 then [4, 4, 4]
               else [0, 4, 4]
               end
      Geom::Point3d.new(*coords)
    end
    inner = outer.map { |point| Geom::Point3d.new(point.x * 0.5 + 1, point.y * 0.5 + 1, point.z * 0.5 + 1) }
    cube = [[0, 1, 2, 3], [4, 7, 6, 5], [0, 4, 5, 1],
            [1, 5, 6, 2], [2, 6, 7, 3], [3, 7, 4, 0]]
    cube.each { |indices| group.entities.add_drawable_face(indices.map { |i| outer[i] }) }
    cube.each { |indices| group.entities.add_drawable_face(indices.map { |i| inner[i] }.reverse) }

    row = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')['rows'].fetch(0)
    assert_in_delta 56.0, row['solid_volume'], 1e-9
  end

  # Seventh re-review: the top cap's inner loop wound the same way as its
  # outer loop describes the same through-hole solid as the reversed winding.
  # Closure, adjacency and integration must share one normalized direction.
  def test_quantity_takeoff_through_hole_ignores_top_loop_winding
    group = model.entities.add_group
    points = [
      [0, 0, 0], [4, 0, 0], [4, 4, 0], [0, 4, 0],
      [0, 0, 1], [4, 0, 1], [4, 4, 1], [0, 4, 1],
      [1, 1, 0], [3, 1, 0], [3, 3, 0], [1, 3, 0],
      [1, 1, 1], [3, 1, 1], [3, 3, 1], [1, 3, 1]
    ].map { |coords| Geom::Point3d.new(*coords) }
    faces = [
      [[0, 3, 2, 1], [[8, 9, 10, 11]]],
      [[4, 5, 6, 7], [[12, 13, 14, 15]]],
      [[0, 1, 5, 4], []], [[1, 2, 6, 5], []], [[2, 3, 7, 6], []], [[3, 0, 4, 7], []],
      [[8, 12, 13, 9], []], [[9, 13, 14, 10], []],
      [[10, 14, 15, 11], []], [[11, 15, 12, 8], []]
    ]
    faces.each do |outer, inners|
      group.entities.add_drawable_face(
        outer.map { |i| points[i] }, inner_loops: inners.map { |indices| indices.map { |i| points[i] } }
      )
    end

    result = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')
    row = result['rows'].fetch(0)
    assert_in_delta 12.0, row['solid_volume'], 1e-9
    assert_equal false, result['truncated']
  end

  # Eighth re-review: nested-shell volume must depend on containment depth,
  # not on the relative winding of the two shells. A concentric cavity wound
  # the same way as its solid still subtracts, giving 64 - 8 = 56 in3.
  def test_quantity_takeoff_concentric_cavity_winding_is_irrelevant
    group = model.entities.add_group
    outer = [[0, 0, 0], [4, 0, 0], [4, 4, 0], [0, 4, 0],
             [0, 0, 4], [4, 0, 4], [4, 4, 4], [0, 4, 4]].map { |c| Geom::Point3d.new(*c) }
    inner = outer.map { |point| Geom::Point3d.new(point.x * 0.5 + 1, point.y * 0.5 + 1, point.z * 0.5 + 1) }
    cube = [[0, 1, 2, 3], [4, 7, 6, 5], [0, 4, 5, 1],
            [1, 5, 6, 2], [2, 6, 7, 3], [3, 7, 4, 0]]
    cube.each { |indices| group.entities.add_drawable_face(indices.map { |i| outer[i] }) }
    # Same winding as the outer shell; the old centroid test reported mutual
    # containment and wrongly produced 64 + 8 = 72 in3.
    cube.each { |indices| group.entities.add_drawable_face(indices.map { |i| inner[i] }) }

    result = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')
    row = result['rows'].fetch(0)
    assert_in_delta 56.0, row['solid_volume'], 1e-9
    assert_equal false, result['truncated']
  end

  # Eighth re-review: a solid island inside a cavity adds back at containment
  # depth two. An offset cavity (4 in3) and island (1 in3) inside a 10 in cube
  # give 1000 - 64 + 1 = 937 in3; a single `any?` outer-shell test loses the
  # second level and returns 935 in3.
  def test_quantity_takeoff_adds_island_nested_inside_cavity
    group = model.entities.add_group
    corners = [[0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 1, 0],
               [0, 0, 1], [1, 0, 1], [1, 1, 1], [0, 1, 1]]
    cube = [[0, 1, 2, 3], [4, 7, 6, 5], [0, 4, 5, 1],
            [1, 5, 6, 2], [2, 6, 7, 3], [3, 7, 4, 0]]
    shell = lambda do |origin, size|
      corners.map { |x, y, z| Geom::Point3d.new(origin[0] + x * size, origin[1] + y * size, origin[2] + z * size) }
    end
    cube.each { |indices| group.entities.add_drawable_face(indices.map { |i| shell.call([0, 0, 0], 10)[i] }) }
    cavity = shell.call([1, 1, 1], 4)
    cube.each { |indices| group.entities.add_drawable_face(indices.map { |i| cavity[i] }.reverse) }
    island = shell.call([2, 2, 2], 1)
    cube.each { |indices| group.entities.add_drawable_face(indices.map { |i| island[i] }) }

    row = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')['rows'].fetch(0)
    assert_in_delta 937.0, row['solid_volume'], 1e-9
  end

  # Eighth re-review: a resolved explicit child face must survive even when a
  # selected ancestor never enters the traversal because the budget is spent.
  # Ancestor de-duplication may only drop children whose ancestor was actually
  # resolved and traversed, not every ancestor that merely appeared in the
  # selection.
  def test_quantity_takeoff_keeps_child_when_selected_ancestor_is_unresolved
    leaf = FakeGroup.new
    face = leaf.entities.add_drawable_face(square_points)
    face.parent = leaf
    model.register(face)
    instance = model.entities.add_component_instance(leaf)
    model.register(instance)
    DccMcp::SketchupAdapter::Commands::MAX_TAKEOFF_IDS.times do
      model.register(model.entities.add_drawable_edge(1.0))
    end

    selection = model.entities.to_a.select { |entity| entity.is_a?(Sketchup::Edge) }
                     .first(DccMcp::SketchupAdapter::Commands::MAX_TAKEOFF_IDS - 2)
                     .map(&:persistent_id)
    selection << face.persistent_id
    selection << instance.persistent_id

    result = @commands.execute(
      'model.quantity_takeoff', 'unit' => 'inches', 'selection_ids' => selection
    )
    row = result['rows'].fetch(0)
    assert_equal 1, row['face_count']
    assert_in_delta 1.0, row['face_area'], 1e-9
    assert_equal true, result['truncated']
  end

  # Ninth re-review: splitting the outer shell's coplanar wall into extra
  # faces does not change its geometry or the enclosed cavity, so the solid
  # volume must be identical. An odd-parity ray containment test double-counts
  # a crossing on a shared split edge (both adjacent triangles count) and
  # misclassifies the cavity as a solid island, changing 1599 in3 to 1601.
  def test_quantity_takeoff_coplanar_shell_splits_do_not_change_volume
    shell = lambda do |entities, rings|
      faces = [rings.first.reverse, rings.last]
      rings.each_cons(2) do |bottom, top|
        4.times do |index|
          following = (index + 1) % 4
          faces << [bottom[index], bottom[following], top[following], top[index]]
        end
      end
      faces.each do |points|
        entities.add_drawable_face(points.map { |point| Geom::Point3d.new(*point) })
      end
    end
    ring = ->(x0, x1, y0, y1, z) { [[x0, y0, z], [x1, y0, z], [x1, y1, z], [x0, y1, z]] }
    inner = [ring.call(1, 2, 0, 1, 0), ring.call(1, 2, 0, 1, 1)]
    direction = 0.577_215_664_901_532_9
    seam_levels = inner.flat_map do |rectangle|
      rectangle.each_with_index.map do |point, index|
        following = rectangle[(index + 1) % 4]
        (4 - (point[0] + following[0]) / 2.0) * direction + point[2]
      end
    end
    seam_levels += inner[0].map { |point| (4 - point[0]) * direction + 0.5 }

    volumes = [[], seam_levels.uniq.sort].map do |levels|
      FakeIds.reset!
      Sketchup.active_model = FakeModel.new
      entities = model.entities.add_group.entities
      shell.call(entities, ([-10] + levels + [10]).map { |z| ring.call(0, 4, -10, 10, z) })
      shell.call(entities, inner)
      result = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')
      assert_equal false, result['truncated']
      result['rows'].fetch(0)['solid_volume']
    end
    assert_in_delta 1599.0, volumes[0], 1e-6
    assert_in_delta volumes[0], volumes[1], 1e-6
  end

  # Ninth re-review: a resolved explicit child must survive ancestor
  # de-duplication even when the shared budget is exactly exhausted by the
  # parent instance entering the traversal. With 497 edges, the child face and
  # its path consume two units and the parent instance the last one; dropping
  # the child because the parent is resolved loses the measurement entirely,
  # since the parent's own child enumeration can no longer pay for it.
  def test_quantity_takeoff_keeps_resolved_child_when_parent_consumes_last_budget
    [496, 497, 498].each do |edge_count|
      FakeIds.reset!
      Sketchup.active_model = FakeModel.new
      current = model
      leaf = FakeGroup.new
      face = leaf.entities.add_drawable_face(square_points)
      face.parent = leaf
      current.register(face)
      instance = current.entities.add_component_instance(leaf)
      current.register(instance)
      edges = edge_count.times.map do
        current.entities.add_drawable_edge(1.0).tap { |edge| current.register(edge) }.persistent_id
      end

      result = @commands.execute(
        'model.quantity_takeoff', 'unit' => 'inches',
        'selection_ids' => edges + [face.persistent_id, instance.persistent_id]
      )
      row = result['rows'].fetch(0)
      assert_equal 1, row['face_count'], "face_count at #{edge_count} edges"
      assert_in_delta 1.0, row['face_area'], 1e-9, "face_area at #{edge_count} edges"
    end
  end

  # Tenth re-review: when the shared budget cuts off placement resolution the
  # path is missing its outer transform and tag, so it must be discarded rather
  # than measured as an unscaled, untagged face. A nested face placed through
  # two instances (2x inner, 3x outer) reads 36 in2 under tag Outer; once the
  # budget is spent before the outer placements are resolved, no 4 in2
  # Untagged row may take its place.
  def test_quantity_takeoff_discards_paths_with_unresolved_placements
    [497, 498].each do |edge_count|
      FakeIds.reset!
      Sketchup.active_model = FakeModel.new
      current = model
      inner = FakeGroup.new
      face = inner.entities.add_drawable_face(square_points)
      face.parent = inner
      current.register(face)
      outer = FakeGroup.new
      outer.entities.add_component_instance(inner, transformation: Geom::ScaleTransform.new(2, 2, 1))
      instance = current.entities.add_component_instance(
        outer, transformation: Geom::ScaleTransform.new(3, 3, 1)
      )
      instance.layer = Sketchup::Layer.new('Outer')
      current.register(instance)
      edges = edge_count.times.map do
        current.entities.add_drawable_edge(1.0).tap { |edge| current.register(edge) }.persistent_id
      end

      result = @commands.execute(
        'model.quantity_takeoff', 'unit' => 'inches', 'selection_ids' => edges + [face.persistent_id]
      )
      rows = result['rows'].select { |row| row['face_count'].positive? }
      if edge_count == 497
        assert_equal 1, rows.length, "rows at #{edge_count} edges"
        assert_equal 'Outer', rows.first['tag']
        assert_in_delta 36.0, rows.first['face_area'], 1e-9
      else
        assert_empty rows, "complete rows at #{edge_count} edges"
        assert_includes result['stop_reasons'], 'max_entities'
      end
    end
  end

  # Tenth re-review: a child already covered by an explicitly selected ancestor
  # must not consume the final budget unit, or an uncovered sibling in the same
  # parent is silently missed. Selecting the first of two definition faces plus
  # the instance must still measure both faces at the exact-fit edge count.
  def test_quantity_takeoff_overlapping_child_does_not_consume_budget
    [495, 496].each do |edge_count|
      FakeIds.reset!
      Sketchup.active_model = FakeModel.new
      current = model
      leaf = FakeGroup.new
      points = square_points
      explicit = leaf.entities.add_drawable_face(points)
      explicit.parent = leaf
      current.register(explicit)
      leaf.entities.add_drawable_face(
        points.map { |point| Geom::Point3d.new(point.x + 2, point.y, point.z) }
      )
      instance = current.entities.add_component_instance(leaf)
      current.register(instance)
      edges = edge_count.times.map do
        current.entities.add_drawable_edge(1.0).tap { |edge| current.register(edge) }.persistent_id
      end

      result = @commands.execute(
        'model.quantity_takeoff', 'unit' => 'inches',
        'selection_ids' => edges + [explicit.persistent_id, instance.persistent_id]
      )
      assert_equal 2, result['rows'].sum { |row| row['face_count'] }, "faces at #{edge_count} edges"
    end
  end

  # Tenth re-review: separate closed solids in one definition must be screened
  # by bounds before any solid-angle sampling. Without the prefilter each
  # placement triggers a per-triangle containment test between the disjoint
  # prisms, costing hundreds of thousands of calculations on the main thread.
  def test_quantity_takeoff_disjoint_shells_skip_solid_angle_sampling
    FakeIds.reset!
    Sketchup.active_model = FakeModel.new
    definition = FakeGroup.new
    prism = lambda do |entities, shift|
      rings = [0, 1].map do |z|
        8.times.map do |index|
          angle = index * 2 * Math::PI / 8
          Geom::Point3d.new(shift + Math.cos(angle), Math.sin(angle), z)
        end
      end
      faces = [rings.first.reverse, rings.last]
      8.times do |index|
        following = (index + 1) % 8
        faces << [rings[0][index], rings[0][following], rings[1][following], rings[1][index]]
      end
      faces.each { |points| entities.add_drawable_face(points) }
    end
    prism.call(definition.entities, 0)
    prism.call(definition.entities, 5)
    4.times { model.entities.add_component_instance(definition) }

    klass = Class.new(DccMcp::SketchupAdapter::Commands) do
      attr_reader :solid_angle_calls

      def takeoff_triangle_solid_angle(*arguments)
        @solid_angle_calls = (@solid_angle_calls || 0) + 1
        super
      end
    end
    command = klass.new
    result = command.execute('model.quantity_takeoff', 'unit' => 'inches')

    assert_nil command.solid_angle_calls, 'disjoint shells must need no solid-angle sampling'
    assert_equal 4, result['rows'].first['component_instances']
    assert_operator result['rows'].first['solid_volume'], :>, 0.0
    assert_equal false, result['truncated']
  end

  # Audit re-review: a definition placed 500 times, reached through a selected
  # face, resolves 499 complete paths after the root consumes one budget unit.
  # The 500th placement hits the cap and flags truncation, but the 499 fully
  # resolved placements must still be measured, not discarded wholesale.
  def test_quantity_takeoff_keeps_resolved_placements_when_budget_cuts_siblings
    definition = FakeGroup.new
    face = definition.entities.add_drawable_face(square_points)
    face.parent = definition
    model.register(face)
    500.times { model.entities.add_component_instance(definition) }

    result = @commands.execute(
      'model.quantity_takeoff', 'unit' => 'inches', 'selection_ids' => [face.persistent_id]
    )
    assert_equal 499, result['rows'].sum { |row| row['face_count'] }
    assert_equal true, result['truncated']
    assert_includes result['stop_reasons'], 'max_entities'
    assert_equal 499, result['entity_count']
  end

  # Audit re-review: an already-covered child must be skipped before the budget
  # guard. With 497 selected edges plus an explicit face inside a component and
  # that instance selected, the face path consumes the final budget unit. The
  # instance child enumeration reaches the same face already counted; charging
  # it again previously produced a false max_entities truncation.
  def test_quantity_takeoff_covered_child_does_not_spend_final_budget_unit
    definition = FakeGroup.new
    face = definition.entities.add_drawable_face(square_points)
    face.parent = definition
    model.register(face)
    instance = model.entities.add_component_instance(definition)
    model.register(instance)
    edges = 497.times.map { model.entities.add_drawable_edge(1.0) }
    edges.each { |edge| model.register(edge) }
    ids = [face.persistent_id, instance.persistent_id] + edges.map(&:persistent_id)

    result = @commands.execute(
      'model.quantity_takeoff', 'unit' => 'inches', 'selection_ids' => ids
    )
    assert_equal false, result['truncated']
    refute_includes result['stop_reasons'], 'max_entities'
    assert_equal 1, result['rows'].sum { |row| row['face_count'] }
    assert_equal 1, result['rows'].sum { |row| row['component_instances'] }
  end

  # Audit re-review: a component with no explicit tag and its face must report
  # the same tag and source whether measured across the whole model or selected
  # on its own. The default layer is a display label, not inherited context.
  def test_quantity_takeoff_default_tag_is_not_inherited_context
    definition = FakeGroup.new
    face = definition.entities.add_drawable_face(square_points)
    face.parent = definition
    model.register(face)
    model.entities.add_component_instance(definition)

    full = @commands.execute('model.quantity_takeoff', 'unit' => 'inches')
    single = @commands.execute(
      'model.quantity_takeoff', 'unit' => 'inches', 'selection_ids' => [face.persistent_id]
    )
    assert_equal [%w[Untagged unassigned]], full['rows'].map { |row| [row['tag'], row['tag_source']] }
    assert_equal single['rows'].map { |row| [row['tag'], row['tag_source']] },
                 full['rows'].map { |row| [row['tag'], row['tag_source']] }
  end
end
