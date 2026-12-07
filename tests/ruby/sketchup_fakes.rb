# frozen_string_literal: true

# An in-memory stand-in for the SketchUp Ruby API.
#
# These fakes exist so the Ruby contract tests can exercise the real read-back
# path instead of stubbing it out. That matters: the read-back is the thing
# under test, and a fake that cannot disagree with the caller would make every
# verification pass vacuously.
#
# So the fakes model state (a persistent-id index, mutable bounds, collections
# that really add and remove) and deliberately expose seams that let a test
# make the read-back fail -- see `drift_bounds` on FakeGroup and the
# `*_result` toggles on the collections. Those seams are how the contract tests
# prove a disagreement is reported rather than swallowed.
#
# This is a stub of the API surface the adapter uses. It is not a SketchUp
# emulator, and it is not host evidence: see compat_matrix.json.

module Sketchup
  class << self
    attr_accessor :active_model

    def version
      '2026.0'
    end
  end

  PAGE_USE_ALL = 1

  class Color
    attr_reader :red, :green, :blue

    def initialize(red, green, blue)
      @red = red
      @green = green
      @blue = blue
    end
  end

  class Material
    attr_accessor :name
    attr_accessor :color, :alpha

    def initialize(name)
      @name = name
      @color = Sketchup::Color.new(0, 0, 0)
      @alpha = 1.0
      @texture = nil
    end

    def display_name
      @name
    end

    def texture
      @texture
    end

    def texture=(value)
      @texture = value.nil? ? nil : FakeTexture.new(value.to_s)
    end
  end

  class Page
    attr_accessor :name, :description

    def initialize(name)
      @name = name
      @description = ''
    end

    def update(_flags)
      true
    end
  end

  # Component instance leaves: geometry lives in the definition, not on the
  # instance itself, which the takeoff traversal follows. A transformation
  # models the accumulated instance scale applied to its definition geometry.
  class ComponentInstance
    attr_accessor :layer, :material, :definition, :transformation, :parent

    def initialize(definition = nil, transformation: nil)
      @definition = definition
      @transformation = transformation
      @layer = FakeLayer.new
      @material = nil
      # Register this instance on its definition so a definition child can be
      # resolved back to the placing instance, like the host's definition path.
      definition.instances << self if definition.respond_to?(:instances)
    end

    # Mirrors SketchUp's ComponentInstance#entities (the definition's entities,
    # reachable through the instance so callers can resolve a path inward).
    def entities
      definition&.entities
    end

    def persistent_id
      @persistent_id ||= FakeIds.next
    end

    def entityID
      persistent_id + 1
    end

    def typename
      'ComponentInstance'
    end

    def valid?
      true
    end
  end

  class Layer
    attr_accessor :name

    def initialize(name)
      @name = name
      @visible = true
    end

    def visible?
      @visible
    end

    def visible=(value)
      @visible = value ? true : false
    end
  end

  # Minimal drawable entities for the read-only quantity-takeoff contract.
  # A face carries its polygon vertices so a closed shell can be measured by
  # the same signed-tetrahedron formula the command uses; an edge carries a
  # length in inches. Both expose the tag/material reads the grouping uses.
  class Vertex
    attr_reader :position

    def initialize(position)
      @position = position
    end
  end

  class Loop
    attr_reader :vertices

    def initialize(points)
      @vertices = points.map { |point| Vertex.new(point) }
    end
  end

  class Face
    attr_accessor :layer, :material, :parent

    def initialize(points, inner_loops: [])
      @outer_loop = Loop.new(points)
      @loops = [@outer_loop] + inner_loops.map { |pts| Loop.new(pts) }
    end

    def outer_loop
      @outer_loop
    end

    def loops
      @loops
    end

    def area
      # Shoelace in the XY plane; enough for deterministic contract totals.
      points = @outer_loop.vertices.map(&:position)
      sum = 0.0
      points.each_with_index do |point, index|
        other = points[(index + 1) % points.length]
        sum += (point.x * other.y) - (other.x * point.y)
      end
      (sum / 2.0).abs
    end

    def typename
      'Face'
    end

    def valid?
      true
    end

    def persistent_id
      @persistent_id ||= FakeIds.next
    end
  end

  class Edge
    attr_accessor :layer, :material, :parent

    def initialize(length, start: nil, end_point: nil)
      @length = length
      @start_point = start
      @end_point = end_point || (start && Geom::Point3d.new(start.x + length, start.y, start.z))
      @layer = FakeLayer.new
    end

    # Optional endpoints let a fixture model a real directed edge so the
    # takeoff can apply direction-specific non-uniform scaling. Edges created
    # without endpoints still answer length and omit these reads.
    def start
      @start_point
    end

    def end
      @end_point
    end

    def length
      @length
    end

    def typename
      'Edge'
    end

    def valid?
      true
    end

    def persistent_id
      @persistent_id ||= FakeIds.next
    end
  end
end

module Geom
  class Point3d
    attr_reader :x, :y, :z

    def initialize(x, y, z)
      @x = x
      @y = y
      @z = z
    end
  end

  # A scale transform exposing the three basis vectors the takeoff reads to
  # derive area/length/volume scale factors. Mirroring is a negative axis.
  class ScaleTransform
    attr_reader :xaxis, :yaxis, :zaxis

    def initialize(sx, sy, sz)
      @xaxis = Struct.new(:x, :y, :z).new(sx, 0.0, 0.0)
      @yaxis = Struct.new(:x, :y, :z).new(0.0, sy, 0.0)
      @zaxis = Struct.new(:x, :y, :z).new(0.0, 0.0, sz)
    end
  end

  # Only the composition the adapter relies on: translation is the component
  # that moves an entity's centre, and rotation/scaling about the centre leave
  # it invariant. Modelling that is what lets the transform read-back assert a
  # concrete expected centre instead of "something happened".
  class Transformation
    attr_reader :translation

    def self.translation(vector)
      new(vector)
    end

    def self.rotation(_center, _axis, _degrees)
      new([0, 0, 0])
    end

    def self.scaling(_center, *_scale)
      new([0, 0, 0])
    end

    def initialize(translation)
      @translation = translation
    end

    def *(other)
      Transformation.new(
        [
          translation[0] + other.translation[0],
          translation[1] + other.translation[1],
          translation[2] + other.translation[2]
        ]
      )
    end
  end
end

class Numeric
  def degrees
    self
  end
end

class FakeTexture
  attr_reader :filename

  def initialize(filename)
    @filename = filename
  end
end

class FakeBounds
  attr_accessor :width, :height, :depth
  attr_accessor :ox, :oy, :oz

  def initialize(width = 1, height = 1, depth = 1, ox = 0, oy = 0, oz = 0)
    @width = width
    @height = height
    @depth = depth
    @ox = ox
    @oy = oy
    @oz = oz
  end

  def empty?
    false
  end

  def min
    Geom::Point3d.new(@ox, @oy, @oz)
  end

  def max
    Geom::Point3d.new(@ox + @width, @oy + @height, @oz + @depth)
  end

  def center
    Geom::Point3d.new(@ox + (@width / 2.0), @oy + (@height / 2.0), @oz + (@depth / 2.0))
  end
end

class FakeFace
  attr_reader :pushed

  def initialize(owner, points)
    @owner = owner
    @points = points
    @pushed = nil
    @normal = Struct.new(:z).new(1)
  end

  def normal
    @normal
  end

  def reverse!
    @normal = Struct.new(:z).new(-1)
    nil
  end

  def pushpull(value)
    @pushed = value
    @owner.apply_extents(@points, value)
  end
end

class FakeGroupEntities
  attr_reader :face

  def initialize(group)
    @group = group
    @values = []
    @circle_points = []
  end

  def add_face(argument)
    points = argument.is_a?(Array) && argument.first.is_a?(Geom::Point3d) ? argument : @circle_points
    @face = FakeFace.new(@group, points)
  end

  # SketchUp's add_circle produces true arc edges, not straight segments, so the
  # face's bounding box is the full diameter no matter how many segments were
  # requested. Modelling the polygon instead would make the extents read-back
  # fail at low segment counts for a cylinder that is in fact correct.
  def add_circle(center, _axis, radius, _segments)
    @circle_points = [
      Geom::Point3d.new(center.x - radius, center.y - radius, center.z),
      Geom::Point3d.new(center.x + radius, center.y - radius, center.z),
      Geom::Point3d.new(center.x + radius, center.y + radius, center.z),
      Geom::Point3d.new(center.x - radius, center.y + radius, center.z)
    ]
    %i[edge1 edge2 edge3]
  end

  def length
    @values.length
  end

  def each(&block)
    @values.each(&block)
  end

  def to_a
    @values.dup
  end

  def <<(entity)
    @values << entity
    self
  end

  # Contract helpers: place real drawable entities into this context with an
  # explicit tag/material so the takeoff grouping can be asserted.
  def add_drawable_face(points, layer: nil, material: nil, inner_loops: [])
    face = Sketchup::Face.new(points, inner_loops: inner_loops)
    face.layer = layer || FakeLayer.new
    face.material = material
    face.parent = @group if @group
    @values << face
    face
  end

  def add_drawable_edge(length, layer: nil, material: nil, start: nil, end_point: nil)
    edge = Sketchup::Edge.new(length, start: start, end_point: end_point)
    edge.layer = layer || FakeLayer.new
    edge.material = material
    edge.parent = @group if @group
    @values << edge
    edge
  end

  def add_component_instance(definition, transformation: nil)
    instance = Sketchup::ComponentInstance.new(definition, transformation: transformation)
    # A host instance placed inside a container reports that container as its
    # parent; takeoff uses it to resolve nested definition paths outward.
    instance.parent = @group if @group
    @values << instance
    # Register definition members so they can be resolved by persistent_id as
    # explicit selections, like a host entity picked inside a component. A
    # definition owned by a group has no model reference; use the active one.
    registry = @model || Sketchup.active_model
    definition&.entities&.to_a&.each { |member| registry.register(member) }
    instance
  end

  # Nested groups for depth-limit fixtures: the new group's entities parent
  # points back at the group so inherited tags resolve along the chain.
  def add_group
    group = FakeGroup.new
    group.parent = @group if @group
    @values << group
    group
  end
end

class FakeLayer
  def name
    'Untagged'
  end
end

class FakeGroup
  attr_accessor :name, :material, :back_material, :layer, :parent
  attr_reader :entities, :instances

  def initialize(members = [])
    @entities = FakeGroupEntities.new(self)
    @instances = []
    members.each { |member| @entities << member }
    @bounds = FakeBounds.new(0, 0, 0)
    @name = ''
    @material = nil
    @back_material = nil
    @layer = FakeLayer.new
    @valid = true
    @id = nil
  end

  # Assigned lazily so a group created outside the model still answers
  # consistently once the model indexes it.
  def persistent_id
    @id ||= FakeIds.next
  end

  def entityID
    persistent_id + 1
  end

  def typename
    'Group'
  end

  def valid?
    @valid
  end

  def invalidate!
    @valid = false
  end

  def hidden?
    false
  end

  def locked?
    false
  end

  def bounds
    @bounds
  end

  # Test seam: make the geometry disagree with what was requested, so the
  # read-back has something real to catch.
  def drift_bounds(width, height, depth)
    @bounds = FakeBounds.new(width, height, depth, @bounds.ox, @bounds.oy, @bounds.oz)
  end

  def translate(vector)
    @bounds = FakeBounds.new(
      @bounds.width, @bounds.height, @bounds.depth,
      @bounds.ox + vector[0], @bounds.oy + vector[1], @bounds.oz + vector[2]
    )
  end

  def apply_extents(points, height)
    xs = points.map(&:x)
    ys = points.map(&:y)
    zs = points.map(&:z)
    @bounds = FakeBounds.new(xs.max - xs.min, ys.max - ys.min, (zs.max + height) - zs.min)
  end
end

module FakeIds
  @next = 100

  def self.next
    @next += 1
  end

  # Reset between tests so a persistent id asserted in one test is not shifted
  # by however many entities earlier tests happened to create.
  def self.reset!
    @next = 100
  end
end

# Enumerable collection with the explicit "make this call fail" seams the
# command layer's own error paths need.
class FakeCollection
  include Enumerable

  def initialize
    @values = []
  end

  def each(&block)
    @values.each(&block)
  end

  def length
    @values.length
  end

  def [](index)
    @values[index]
  end

  def add_existing(item)
    @values << item
    item
  end

  protected

  attr_reader :values
end

class FakeEntities < FakeCollection
  def initialize(model)
    super()
    @model = model
  end

  # SketckUp's Entities#add_group accepts either a variadic list or a single
  # array of entities. Flatten so both call shapes produce one member per
  # entity -- without this the member count read-back compares a nested array
  # against a flat one and reports a mismatch that is an artifact of the fake.
  def add_group(*members)
    group = FakeGroup.new(members.flatten)
    @model.register(group)
    @values << group
    group
  end

  def erase_entities(list)
    list.each do |entity|
      @values.delete(entity)
      @model.unregister(entity.persistent_id)
      entity.invalidate! if entity.respond_to?(:invalidate!)
    end
    list
  end

  def transform_entities(transformation, list)
    list.each { |entity| entity.translate(transformation.translation) }
    list
  end

  def add_drawable_face(points, layer: nil, material: nil, inner_loops: [])
    face = Sketchup::Face.new(points, inner_loops: inner_loops)
    face.layer = layer || FakeLayer.new
    face.material = material
    @values << face
    face
  end

  def add_drawable_edge(length, layer: nil, material: nil)
    edge = Sketchup::Edge.new(length)
    edge.layer = layer || FakeLayer.new
    edge.material = material
    @values << edge
    edge
  end

  def add_component_instance(definition, transformation: nil)
    instance = Sketchup::ComponentInstance.new(definition, transformation: transformation)
    @values << instance
    instance
  end
end

class FakeMaterials < FakeCollection
  attr_accessor :remove_result

  def initialize
    super
    @remove_result = true
  end

  def add(name)
    material = Sketchup::Material.new(name)
    @values << material
    material
  end

  def remove(material)
    @values.delete(material) if @remove_result
    @remove_result
  end
end

class FakePages < FakeCollection
  attr_accessor :erase_result

  def initialize
    super
    @erase_result = true
  end

  def add(name)
    page = Sketchup::Page.new(name)
    @values << page
    page
  end

  def erase(page)
    @values.delete(page) if @erase_result
    @erase_result
  end
end

class FakeLayers < FakeCollection
  attr_accessor :remove_result

  def initialize
    super
    @remove_result = true
    @values << Sketchup::Layer.new('Untagged')
  end

  def add(name)
    layer = Sketchup::Layer.new(name)
    @values << layer
    layer
  end

  def remove(layer)
    @values.delete(layer) if @remove_result
    @remove_result
  end
end

class FakeSelection < FakeCollection
  def clear
    @values.clear
  end

  def add(list)
    list.each { |entity| @values << entity unless @values.include?(entity) }
    self
  end
end

class FakeModel
  attr_reader :entities, :materials, :pages, :layers, :selection, :definitions
  attr_reader :commits, :aborts, :import_call, :export_call
  attr_accessor :modified

  def modified?
    @modified
  end

  def initialize
    @entities = FakeEntities.new(self)
    @materials = FakeMaterials.new
    @pages = FakePages.new
    @layers = FakeLayers.new
    @selection = FakeSelection.new
    @definitions = []
    @commits = 0
    @aborts = 0
    @index = {}
    @path = ''
    @modified = true
  end

  def valid?
    true
  end

  def title
    'Fake Model'
  end

  def name
    'Fake Model'
  end

  def guid
    'fake-guid'
  end

  def path
    @path
  end

  def active_layer
    @layers[0]
  end

  def active_path
    nil
  end

  def bounds
    FakeBounds.new(0, 0, 0)
  end

  def register(entity)
    @index[entity.persistent_id] = entity
    entity
  end

  def unregister(persistent_id)
    @index.delete(persistent_id)
  end

  def find_entity_by_persistent_id(persistent_id)
    @index[persistent_id]
  end

  def start_operation(_name, _disable_ui)
    true
  end

  def commit_operation
    @commits += 1
    true
  end

  def abort_operation
    @aborts += 1
    true
  end

  def save(target = nil)
    destination = target || @path
    return false if destination.to_s.empty?

    File.write(destination, 'fake sketchup model')
    @path = destination
    @modified = false
    true
  end

  def save_copy(target)
    File.write(target, 'fake sketchup model copy')
    true
  end

  def import(path, options = nil)
    @import_call = [path, options]
    true
  end

  def export(path, options = nil)
    @export_call = [path, options]
    File.write(path, 'fake export payload')
    true
  end
end
