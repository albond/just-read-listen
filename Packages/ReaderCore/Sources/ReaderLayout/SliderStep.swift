/// The value one step up or down from `value` on a slider of whole steps: the buttons beside the size, speed and
/// margin sliders move by it, so a value can be set without hitting the thumb.
public enum SliderStep {
    /// `value` moved `steps` steps of `step`, kept on the grid of steps from the bottom of `range` and inside it.
    public static func moved(_ value: Double, by steps: Int, step: Double, in range: ClosedRange<Double>) -> Double {
        guard step > 0 else { return min(max(value, range.lowerBound), range.upperBound) }
        let index = ((value - range.lowerBound) / step).rounded() + Double(steps)
        let moved = range.lowerBound + index * step
        // Rounded to the step's own precision, so 0.1 steps give 1.1, not 1.1000000000000001.
        let scale = 1e9
        return min(max((moved * scale).rounded() / scale, range.lowerBound), range.upperBound)
    }

    /// The reading speeds the player strip offers: the usual steps, and `current` among them when it is none
    /// of them (the Listen sheet sets it in steps of 0.1).
    public static func speeds(around current: Double) -> [Double] {
        let steps: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3]
        return steps.contains(current) ? steps : (steps + [current]).sorted()
    }
}
