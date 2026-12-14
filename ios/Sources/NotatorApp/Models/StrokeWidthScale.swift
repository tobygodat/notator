/// Reserve three quarters of the track for everyday handwriting while retaining broad saved widths.
struct StrokeWidthScale {
    let range: ClosedRange<Float>
    let handwriting: Bool

    func position(for width: Float) -> Float {
        let width = min(max(width, range.lowerBound), range.upperBound)
        if handwriting {
            if width <= 1 { return 0.75 * (width - range.lowerBound) / (1 - range.lowerBound) }
            return 0.75 + 0.25 * (width - 1) / (range.upperBound - 1)
        }
        return (width - range.lowerBound) / (range.upperBound - range.lowerBound)
    }

    func width(at position: Float) -> Float {
        let t = min(max(position, 0), 1)
        guard handwriting else { return range.lowerBound + t * (range.upperBound - range.lowerBound) }
        if t <= 0.75 {
            return range.lowerBound + (1 - range.lowerBound) * t / 0.75
        }
        return 1 + (range.upperBound - 1) * (t - 0.75) / 0.25
    }
}
