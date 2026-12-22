var filter = RotationFilter()
for (index, placement) in [
  (0.0, -1.0, Mount.portrait), (-1, 0, .leftEdgeDown), (1, 0, .rightEdgeDown), (0, 1, .upsideDown),
  (0, -1, .portrait),
].enumerated() {
  let (x, y, mount) = placement
  let t = Double(index)
  let initial = filter.mount
  precondition(!filter.update(x: x, y: y, time: t))
  precondition(!filter.update(x: x, y: y, time: t + 0.1))
  precondition(filter.update(x: x, y: y, time: t + 0.2) == (initial != mount))
  precondition(!filter.update(x: 0, y: 0, time: t + 0.3))
  precondition(!filter.update(x: 0.7, y: 0.7, time: t + 0.5))
  precondition(filter.mount == mount)
}
print("rotation checks passed")
