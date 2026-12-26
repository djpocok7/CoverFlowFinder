import Foundation

/// The place a coordinate is in, from a bundled list of populated places (GeoNames). Works offline:
/// coordinates never leave the Mac. The list has places' centers, not borders, so results close to
/// a border or in a small town's outskirts can name a neighbor.
final class PlaceNames: @unchecked Sendable {
    struct Place: Equatable {
        /// nil when no town is near
        let city: String?
        let state: String?
        let country: String?

        /// "Krabi, Krabi, Thailand" → "Krabi, Thailand"; nil when nothing is known
        var description: String? {
            var parts: [String] = []
            for part in [city, state, country].compactMap({ $0 }) where !parts.contains(part) {
                parts.append(part)
            }
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        }
    }

    /// nil when the app's resource is missing or damaged
    static let shared = Bundle.main.url(forResource: "PlaceNames", withExtension: "bin").flatMap(PlaceNames.init(url:))

    /// Farther from any town than this, only the state and country are given, and only when all
    /// places around agree on them
    private static let maxCityDistance = 20.0
    /// Farther than this from any place (at sea), nothing is
    private static let maxDistance = 100.0
    private static let kilometresPerDegree = 111.195

    private let data: Data
    private let placeCount: Int
    // Byte offsets of the file's columns (see scripts/build-place-names.py)
    private let cells = 24
    private let latitudes, longitudes, populations, nameOffsets, regionNameOffsets, countryNameOffsets, placeRegions, countries, names: Int

    init?(url: URL) {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped), data.count > 24,
              data.prefix(8) == Data("FFPLACE2".utf8) else { return nil }
        let header = data.withUnsafeBytes { bytes in
            [8, 12, 16].map { Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self))) }
        }
        let (placeCount, regionCount, nameBytes) = (header[0], header[1], header[2])
        latitudes = cells + (180 * 360 + 1) * 4
        longitudes = latitudes + placeCount * 4
        populations = longitudes + placeCount * 4
        nameOffsets = populations + placeCount * 4
        regionNameOffsets = nameOffsets + placeCount * 4
        countryNameOffsets = regionNameOffsets + regionCount * 4
        placeRegions = countryNameOffsets + regionCount * 4
        countries = placeRegions + placeCount * 2
        names = countries + regionCount * 2
        guard data.count == names + nameBytes else { return nil }
        self.data = data
        self.placeCount = placeCount
    }

    func place(latitude: Double, longitude: Double) -> Place? {
        guard latitude.isFinite, longitude.isFinite, abs(latitude) <= 90, abs(longitude) <= 180 else { return nil }
        // Devices without a fix write 0, 0
        guard latitude != 0 || longitude != 0 else { return nil }
        return data.withUnsafeBytes { bytes in
            let nearby = candidates(latitude: latitude, longitude: longitude, in: bytes)
            guard let nearest = nearby.min(by: { $0.distance < $1.distance }) else { return nil }
            let country = countryCode(of: nearest.index, in: bytes)
            // Larger cities reach farther from their center than villages do: a photo taken in a big
            // city's suburbs isn't in the village next to it. Never across a border.
            let city = nearby
                .filter { $0.distance <= Self.maxCityDistance && countryCode(of: $0.index, in: bytes) == country }
                .min { reach($0, in: bytes) < reach($1, in: bytes) }
            let region = region(of: (city ?? nearest).index, in: bytes)
            // Without a town near, the closest place can be in another state (or country)
            let around = city == nil ? nearby.filter { $0.distance <= nearest.distance * 1.5 } : []
            guard around.allSatisfy({ countryCode(of: $0.index, in: bytes) == country }) else { return nil }
            let isStateCertain = around.allSatisfy { self.region(of: $0.index, in: bytes) == region }
            let state = isStateCertain ? name(at: regionNameOffsets + region * 4, in: bytes) : ""
            return Place(
                city: city.map { name(at: nameOffsets + $0.index * 4, in: bytes) },
                state: state.isEmpty ? nil : state,
                country: name(at: countryNameOffsets + region * 4, in: bytes)
            )
        }
    }

    private typealias Candidate = (index: Int, distance: Double)

    private func reach(_ candidate: Candidate, in bytes: UnsafeRawBufferPointer) -> Double {
        let population = max(1000, Double(uint32(populations + candidate.index * 4, in: bytes)))
        return candidate.distance / pow(population, 0.2)
    }

    /// The places within `maxDistance`
    private func candidates(latitude: Double, longitude: Double, in bytes: UnsafeRawBufferPointer) -> [Candidate] {
        let latitudeReach = Self.maxDistance / Self.kilometresPerDegree
        let rows = max(0, Int(latitude + 90 - latitudeReach))...min(179, Int(latitude + 90 + latitudeReach))
        // Meridians converge: near the poles every longitude is close
        let widest = cos(min(90, abs(latitude) + latitudeReach) * .pi / 180)
        let longitudeReach = min(180, latitudeReach / max(widest, 0.001))
        let firstColumn = Int((longitude + 180 - longitudeReach).rounded(.down))
        let columnCount = min(360, Int((longitude + 180 + longitudeReach).rounded(.down)) - firstColumn + 1)

        var found: [Candidate] = []
        for row in rows {
            for offset in 0..<columnCount {
                let column = ((firstColumn + offset) % 360 + 360) % 360  // Across the date line
                let cell = cells + (row * 360 + column) * 4
                let start = Int(uint32(cell, in: bytes)), end = Int(uint32(cell + 4, in: bytes))
                guard start < end, end <= placeCount else { continue }
                for index in start..<end {
                    let placeLatitude = Double(Int32(bitPattern: uint32(latitudes + index * 4, in: bytes))) / 100_000
                    let placeLongitude = Double(Int32(bitPattern: uint32(longitudes + index * 4, in: bytes))) / 100_000
                    let distance = Self.distance(latitude, longitude, placeLatitude, placeLongitude)
                    if distance <= Self.maxDistance {
                        found.append((index, distance))
                    }
                }
            }
        }
        return found
    }

    /// Great-circle distance in kilometres
    private static func distance(_ latitude1: Double, _ longitude1: Double, _ latitude2: Double, _ longitude2: Double) -> Double {
        let radians = Double.pi / 180
        let a = pow(sin((latitude2 - latitude1) * radians / 2), 2)
            + cos(latitude1 * radians) * cos(latitude2 * radians) * pow(sin((longitude2 - longitude1) * radians / 2), 2)
        return 2 * asin(min(1, a.squareRoot())) / radians * kilometresPerDegree
    }

    // MARK: - Reading the file

    private func uint32(_ offset: Int, in bytes: UnsafeRawBufferPointer) -> UInt32 {
        UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    private func uint16(_ offset: Int, in bytes: UnsafeRawBufferPointer) -> UInt16 {
        UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
    }

    private func region(of place: Int, in bytes: UnsafeRawBufferPointer) -> Int {
        Int(uint16(placeRegions + place * 2, in: bytes))
    }

    private func countryCode(of place: Int, in bytes: UnsafeRawBufferPointer) -> String {
        let region = region(of: place, in: bytes)
        return String(decoding: bytes[(countries + region * 2)..<(countries + region * 2 + 2)], as: UTF8.self)
    }

    /// The name whose offset is stored at `offset`
    private func name(at offset: Int, in bytes: UnsafeRawBufferPointer) -> String {
        String(decoding: bytes[(names + Int(uint32(offset, in: bytes)))...].prefix { $0 != 0 }, as: UTF8.self)
    }
}
