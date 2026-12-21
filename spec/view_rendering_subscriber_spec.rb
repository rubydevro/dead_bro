# frozen_string_literal: true

require "spec_helper"
require "dead_bro/view_rendering_subscriber"

RSpec.describe DeadBro::ViewRenderingSubscriber do
  before do
    described_class.subscribe!
    Thread.current[DeadBro::TRACKING_START_TIME_KEY] = Time.now
  end

  after do
    described_class.take_aggregates
    ActiveSupport::Notifications.unsubscribe(described_class::RENDER_TEMPLATE_EVENT)
    ActiveSupport::Notifications.unsubscribe(described_class::RENDER_PARTIAL_EVENT)
    ActiveSupport::Notifications.unsubscribe(described_class::RENDER_COLLECTION_EVENT)
    described_class::RENDER_COMPONENT_EVENTS.each { |event| ActiveSupport::Notifications.unsubscribe(event) }
    Thread.current[DeadBro::TRACKING_START_TIME_KEY] = nil
  end

  def render(event, identifier, **payload)
    ActiveSupport::Notifications.instrument(event, identifier: identifier, **payload) {}
  end

  it "aggregates renders per template, most rendered first" do
    described_class.start_request_tracking
    render(described_class::RENDER_TEMPLATE_EVENT, "/srv/app/views/shipments/show.html.erb")
    3.times { render(described_class::RENDER_PARTIAL_EVENT, "/srv/app/views/shipments/_stop.html.erb", cache_key: "stop/1") }
    render(described_class::RENDER_COLLECTION_EVENT, "/srv/app/views/shipments/_parcel.html.erb", count: 12, cached_count: 4)

    views = described_class.stop_request_tracking

    expect(views.map { |v| v[:identifier] }.first).to eq("views/shipments/_stop.html.erb")
    expect(views.first).to include(type: "partial", count: 3, cache_hit_count: 3)
    expect(views.find { |v| v[:type] == "collection" }).to include(collection_count: 12, collection_cached_count: 4)
    expect(views.find { |v| v[:type] == "template" }[:rendered_at_min]).to be_a(Integer)
  end

  it "sets nothing up until the first render" do
    described_class.start_request_tracking

    expect(Thread.current[described_class::THREAD_LOCAL_AGGREGATES_KEY]).to be_nil
    expect(described_class.stop_request_tracking).to eq([])
  end

  it "hands the aggregates over unsorted, for the dispatcher to sort" do
    described_class.start_request_tracking
    render(described_class::RENDER_TEMPLATE_EVENT, "/srv/app/views/shipments/show.html.erb")
    2.times { render(described_class::RENDER_PARTIAL_EVENT, "/srv/app/views/shipments/_stop.html.erb") }

    aggregates = described_class.take_aggregates

    expect(aggregates).to be_a(Hash)
    expect(Thread.current[described_class::THREAD_LOCAL_AGGREGATES_KEY]).to be_nil
    expect(described_class.sort_aggregates(aggregates).map { |v| v[:count] }).to eq([2, 1])
  end

  it "ignores renders outside a tracked request" do
    render(described_class::RENDER_TEMPLATE_EVENT, "/srv/app/views/shipments/show.html.erb")

    expect(Thread.current[described_class::THREAD_LOCAL_AGGREGATES_KEY]).to be_nil
  end

  describe "ViewComponent renders" do
    def render_component(event, name, identifier = "/srv/app/app/components/admin/index/table_row_component.rb")
      ActiveSupport::Notifications.instrument(event, name: name, identifier: identifier) {}
    end

    it "aggregates them per component class, under both event names" do
      described_class.start_request_tracking
      3.times { render_component("render.view_component", "Admin::Index::TableRowComponent") }
      render_component("!render.view_component", "Admin::Index::TableRowComponent")
      render_component("render.view_component", "Admin::PanelComponent", "/srv/app/app/components/admin/panel_component.rb")

      views = described_class.stop_request_tracking

      expect(views.first).to include(identifier: "Admin::Index::TableRowComponent", type: "component", count: 4)
      expect(views.map { |v| v[:identifier] }).to include("Admin::PanelComponent")
      expect(described_class.analyze_view_performance(views)[:by_type]).to eq("component" => 5)
    end

    it "falls back to the source path when the payload has no class name" do
      described_class.start_request_tracking
      render_component("render.view_component", nil)

      expect(described_class.stop_request_tracking.first[:identifier]).to eq("admin/index/table_row_component.rb")
    end
  end

  describe ".instrument_view_components!" do
    let(:instrumentation) { Module.new }
    let(:base) { Class.new }

    before do
      DeadBro.reset_configuration!
      stub_const("ViewComponent::Instrumentation", instrumentation)
      stub_const("ViewComponent::Base", base)
    end

    after { DeadBro.reset_configuration! }

    it "turns on ViewComponent's instrumentation when the app hasn't" do
      described_class.instrument_view_components!

      expect(base.ancestors.first).to eq(instrumentation)
    end

    it "also sets Instrumentation.enabled, which ViewComponent 4 checks on each render" do
      instrumentation.singleton_class.send(:attr_accessor, :enabled)

      described_class.instrument_view_components!

      expect(instrumentation.enabled).to be(true)
      expect(base.ancestors.first).to eq(instrumentation)
    end

    it "doesn't prepend it twice when the app already turned it on" do
      base.prepend(instrumentation)
      expect(base).not_to receive(:prepend)

      described_class.instrument_view_components!
    end

    it "leaves ViewComponent as it is when view_components_enabled is off" do
      DeadBro.configuration.view_components_enabled = false

      described_class.instrument_view_components!

      expect(base.ancestors).not_to include(instrumentation)
    end
  end
end
