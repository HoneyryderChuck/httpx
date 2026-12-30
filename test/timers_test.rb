# frozen_string_literal: true

require_relative "test_helper"

class TimersTest < Minitest::Test
  def test_timers_wait_interval
    timers = HTTPX::Timers.new

    assert timers.wait_interval.nil?
    assert timers.empty?

    # cancelled timers do not set a wait interval
    [1, 30, 60].each do |seconds|
      timers.after(seconds) { raise "cancelled timer fired" }.cancel
    end

    assert timers.wait_interval.nil?
    assert timers.empty?

    timers.after(30) {}

    assert timers.wait_interval == 30
    assert !timers.empty?
  end

  def test_timers_registered_by_a_firing_timer_wait_for_their_own_interval
    timers = HTTPX::Timers.new
    fired = []
    timers.after(0.01) do
      fired << :first
      timers.after(0.01) { fired << :nested }
    end

    timers.wait_interval
    sleep 0.02
    timers.fire

    assert_equal [:first], fired
    refute_predicate timers, :empty?
  end

  def test_timers_registered_by_a_firing_timer_with_no_interval_fire_on_the_next_pass
    timers = HTTPX::Timers.new
    fired = []
    timers.after(0) do
      fired << :first
      timers.after(0) { fired << :nested }
    end

    timers.wait_interval

    assert_equal [:first], fired

    timers.wait_interval

    assert_equal %i[first nested], fired
    assert_predicate timers, :empty?
  end

  def test_timers_left_to_fire_survive_a_raising_callback
    timers = HTTPX::Timers.new
    fired = []
    timers.after(0.01) do
      fired << :first
      raise "boom" if fired.count(:first) == 1
    end
    timers.after(0.02) { fired << :second }
    timers.after(0.5) { fired << :late }

    timers.wait_interval
    sleep 0.03

    assert_raises(RuntimeError) { timers.fire }
    timers.wait_interval
    sleep 0.03
    timers.fire

    assert_includes fired, :second
    refute_includes fired, :late
    assert_operator timers.wait_interval, :>, 0.1
  end

  def test_timers_raising_callback_fires_again_on_the_next_pass
    timers = HTTPX::Timers.new
    raised = 0
    timers.after(0.01) do
      raised += 1
      raise "boom"
    end

    timers.wait_interval
    sleep 0.02

    assert_raises(RuntimeError) { timers.fire }
    assert_raises(RuntimeError) { timers.wait_interval }
    assert_equal 2, raised
    refute_predicate timers, :empty?
  end

  def test_timers_cancelling_themselves_do_not_skip_the_ones_of_the_same_interval
    timers = HTTPX::Timers.new
    fired = []
    first = timers.after(0.01) do
      fired << :first
      first.cancel
    end
    timers.after(0.01) { fired << :second }

    timers.wait_interval
    sleep 0.02
    timers.fire

    assert_equal %i[first second], fired
  end

  def timers_cancelling_timer_callbacks_keeps_other_callbacks
    timers = HTTPX::Timers.new
    fired = []
    cancelled = timers.after(0) { raise "cancelled timer fired" }
    timers.after(0) { fired << :active }
    cancelled.cancel

    assert timers.wait_interval.nil?
    assert fired == [:active]
    assert timers.empty?
  end
end
