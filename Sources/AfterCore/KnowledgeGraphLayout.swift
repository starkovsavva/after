import Foundation

/// A viewport-independent layout of the graph presented by the library.
public enum KnowledgeGraphLayout {
    public struct Edge: Equatable, Sendable {
        public let source: String
        public let target: String

        public init(source: String, target: String) {
            self.source = source
            self.target = target
        }
    }

    public struct Result: Sendable {
        public let positions: [String: CGPoint]
        public let bounds: CGRect
    }

    private typealias Point = SIMD2<Double>
    private static let scenePadding = 46.0
    private static let nodeSpacing = 42.0
    private static let linkLength = 76.0

    /// Ordering and duplicate edges do not affect the result. Edges whose
    /// endpoints are absent are discarded before computing components.
    public static func make(nodeIDs: [String], edges: [Edge]) -> Result {
        let ids = Set(nodeIDs).sorted()
        guard !ids.isEmpty else { return Result(positions: [:], bounds: CGRect()) }
        let indices = Dictionary(uniqueKeysWithValues: zip(ids, ids.indices))
        let links = Set(edges.compactMap { edge -> Link? in
            guard let source = indices[edge.source], let target = indices[edge.target], source != target else { return nil }
            return Link(source: min(source, target), target: max(source, target))
        })
        var neighbors = Array(repeating: [Int](), count: ids.count)
        for link in links {
            neighbors[link.source].append(link.target)
            neighbors[link.target].append(link.source)
        }
        for index in neighbors.indices { neighbors[index].sort() }

        var connected: [[Int]] = []
        var isolated: [Int] = []
        var visited = Array(repeating: false, count: ids.count)
        for index in ids.indices where !visited[index] {
            if neighbors[index].isEmpty {
                visited[index] = true
                isolated.append(index)
            } else {
                connected.append(traverse(from: index, neighbors: neighbors, visited: &visited))
            }
        }
        connected.sort { lhs, rhs in lhs.count == rhs.count ? lhs[0] < rhs[0] : lhs.count > rhs.count }
        var groups = connected.map { layout(component: $0, neighbors: neighbors) }
        if !isolated.isEmpty { groups.append(layout(isolated: isolated)) }
        return pack(groups, ids: ids)
    }

    private struct Link: Hashable {
        let source: Int
        let target: Int
    }

    private struct Group {
        let nodes: [Int]
        let points: [Point]
        let minimum: Point
        let size: Point

        init(nodes: [Int], points: [Point]) {
            self.nodes = nodes
            self.points = points
            let xs = points.map(\.x), ys = points.map(\.y)
            minimum = Point(xs.min() ?? 0, ys.min() ?? 0)
            size = Point(xs.max() ?? 0, ys.max() ?? 0) - minimum
        }
    }

    private static func traverse(from anchor: Int, neighbors: [[Int]], visited: inout [Bool]) -> [Int] {
        var component = [anchor]
        visited[anchor] = true
        var cursor = 0
        while cursor < component.count {
            for neighbor in neighbors[component[cursor]] where !visited[neighbor] {
                visited[neighbor] = true
                component.append(neighbor)
            }
            cursor += 1
        }
        return component
    }

    private static func layout(component: [Int], neighbors: [[Int]]) -> Group {
        let anchor = component.min { lhs, rhs in
            if neighbors[lhs].count == neighbors[rhs].count { return lhs < rhs }
            return neighbors[lhs].count > neighbors[rhs].count
        } ?? component[0]
        // The high-degree vertex starts in the center. Breadth-first order
        // seeds related vertices near each other before running the forces.
        let local = Dictionary(uniqueKeysWithValues: zip(component, component.indices))
        let localNeighbors = component.map { neighbors[$0].compactMap { local[$0] } }
        var visited = Array(repeating: false, count: component.count)
        let traversal = traverse(from: local[anchor] ?? 0, neighbors: localNeighbors, visited: &visited)
        let nodes = traversal.map { component[$0] }
        let goldenAngle = Double.pi * (3 - sqrt(5))
        var points = nodes.indices.map { index in
            let radius = nodeSpacing * sqrt(Double(index)) * 0.81
            let angle = Double(index) * goldenAngle
            return Point(cos(angle) * radius, sin(angle) * radius)
        }
        if points.count <= 320 {
            let orderedIndices = Dictionary(uniqueKeysWithValues: zip(nodes, nodes.indices))
            let links = nodes.enumerated().flatMap { index, node in
                neighbors[node].compactMap { target -> Link? in
                    guard let targetIndex = orderedIndices[target], index < targetIndex else { return nil }
                    return Link(source: index, target: targetIndex)
                }
            }
            relax(&points, links: links)
        }
        spreadDenseComponent(&points)
        return Group(nodes: nodes, points: separate(points))
    }

    private static func relax(_ points: inout [Point], links: [Link]) {
        let pairs = points.count * (points.count - 1) / 2
        let iterations = min(90, max(16, 2_500_000 / (pairs + links.count)))
        let repulsion = linkLength * linkLength
        var displacements = Array(repeating: Point.zero, count: points.count)
        for iteration in 0..<iterations {
            for left in points.indices {
                displacements[left] -= points[left] * 0.19
                for right in (left + 1)..<points.count {
                    let delta = points[left] - points[right]
                    let squaredDistance = max(delta.x * delta.x + delta.y * delta.y, 0.01)
                    let force = delta * (repulsion / squaredDistance)
                    displacements[left] += force
                    displacements[right] -= force
                }
            }
            for link in links {
                let delta = points[link.source] - points[link.target]
                let distance = hypot(delta.x, delta.y)
                let force = delta * (distance / linkLength)
                displacements[link.source] -= force
                displacements[link.target] += force
            }
            let progress = Double(iteration) / Double(iterations)
            let maxMove = 1.2 + 23 * (1 - progress) * (1 - progress)
            for index in points.indices {
                let move = displacements[index]
                let distance = hypot(move.x, move.y)
                points[index] += move * (distance > maxMove ? maxMove / distance : 1)
                displacements[index] = .zero
            }
        }
    }

    private static func spreadDenseComponent(_ points: inout [Point]) {
        let count = Double(points.count)
        let center = points.reduce(.zero, +) / count
        let totalSquaredDistance = points.reduce(0.0) { total, point in
            let delta = point - center
            return total + delta.x * delta.x + delta.y * delta.y
        }
        let radius = sqrt(totalSquaredDistance / count)
        // Dense links pull nodes into a small disk. Allocate enough area for
        // the whole component before correcting individual collisions.
        let target = nodeSpacing * sqrt(count) * 0.57
        if radius > 0, radius < target {
            for index in points.indices { points[index] = (points[index] - center) * (target / radius) }
        }
    }

    private struct Cell: Hashable {
        let column: Int
        let row: Int

        init(_ point: Point) {
            column = Int(floor(point.x / KnowledgeGraphLayout.nodeSpacing))
            row = Int(floor(point.y / KnowledgeGraphLayout.nodeSpacing))
        }

        init(column: Int, row: Int) {
            self.column = column
            self.row = row
        }
    }

    /// Forces alone may overlap nodes in dense components. Place any colliding
    /// nodes at the nearest free sampled point within a bounded local search.
    private static func separate(_ points: [Point]) -> [Point] {
        var occupied: [Cell: [Point]] = [:]
        let fallbackOrigin = Point(points.map(\.x).min() ?? 0, (points.map(\.y).max() ?? 0) + nodeSpacing * 2)
        let fallbackColumns = max(1, Int(ceil(sqrt(Double(points.count) * 1.45))))
        var fallbackIndex = 0
        let offsets = (1...6).flatMap { ring in
            let sectors = 8 * ring
            let radius = nodeSpacing * 0.48 * Double(ring)
            return (0..<sectors).map { sector in
                let angle = 2 * Double.pi * Double(sector) / Double(sectors) + Double(ring) * 0.25
                return Point(cos(angle) * radius, sin(angle) * radius)
            }
        }
        return points.map { point in
            var candidate = point
            if !available(candidate, occupied: occupied) {
                if let nearby = offsets.lazy.map({ point + $0 }).first(where: { available($0, occupied: occupied) }) {
                    candidate = nearby
                } else {
                    repeat {
                        candidate = fallbackOrigin + Point(Double(fallbackIndex % fallbackColumns) * nodeSpacing,
                                                           Double(fallbackIndex / fallbackColumns) * nodeSpacing)
                        fallbackIndex += 1
                    } while !available(candidate, occupied: occupied)
                }
            }
            occupied[Cell(candidate), default: []].append(candidate)
            return candidate
        }
    }

    private static func available(_ point: Point, occupied: [Cell: [Point]]) -> Bool {
        let cell = Cell(point)
        for row in (cell.row - 1)...(cell.row + 1) {
            for column in (cell.column - 1)...(cell.column + 1) {
                for neighbor in occupied[Cell(column: column, row: row)] ?? [] {
                    let delta = point - neighbor
                    if delta.x * delta.x + delta.y * delta.y < nodeSpacing * nodeSpacing { return false }
                }
            }
        }
        return true
    }

    private static func layout(isolated nodes: [Int]) -> Group {
        let columns = max(1, Int(ceil(sqrt(Double(nodes.count) * 1.45))))
        let spacing = nodeSpacing * 1.6
        let points = nodes.indices.map { i in Point(Double(i % columns) * spacing, Double(i / columns) * spacing) }
        return Group(nodes: nodes, points: points)
    }

    private static func pack(_ groups: [Group], ids: [String]) -> Result {
        let gap = nodeSpacing * 1.65
        let area = groups.reduce(0.0) { $0 + ($1.size.x + gap) * ($1.size.y + gap) }
        let rowWidth = max(groups.map(\.size.x).max() ?? 0, sqrt(area * 1.48))
        var origin = Point.zero
        var rowHeight = 0.0
        var right = 0.0
        var positions = [String: CGPoint](minimumCapacity: ids.count)
        for group in groups {
            if origin.x > 0, origin.x + group.size.x > rowWidth {
                origin = Point(0, origin.y + rowHeight + gap)
                rowHeight = 0
            }
            for (node, point) in zip(group.nodes, group.points) {
                let position = origin + point - group.minimum + Point(repeating: scenePadding)
                positions[ids[node]] = CGPoint(x: position.x, y: position.y)
            }
            right = max(right, origin.x + group.size.x)
            rowHeight = max(rowHeight, group.size.y)
            origin.x += group.size.x + gap
        }
        let size = CGSize(width: right + 2 * scenePadding, height: origin.y + rowHeight + 2 * scenePadding)
        let bounds = CGRect(origin: CGPoint(x: 0, y: 0), size: size)
        return Result(positions: positions, bounds: bounds)
    }
}
