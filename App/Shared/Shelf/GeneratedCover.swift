import NaturalLanguage
import SwiftUI

/// A small deterministic random source: the same book always gets the same cover.
nonisolated struct CoverRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> Double {
        state = state &+ 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return Double(z >> 11) / Double(1 << 53)
    }

    mutating func range(_ low: Double, _ high: Double) -> Double { low + (high - low) * next() }
    mutating func pick(_ count: Int) -> Int { min(Int(next() * Double(count)), count - 1) }
}

/// The look of a drawn cover: colours, picture and layout, all derived from the book's title and author.
nonisolated struct CoverArt {
    struct Palette {
        let background: Color
        let first: Color
        let second: Color
        /// Text on the background.
        let ink: Color
    }

    nonisolated enum Motif: String, CaseIterable, Codable, Sendable {
        case sun, arcs, dots, rings, stripes, waves, blocks, stars, ridges, monogram
    }

    enum Layout: CaseIterable {
        /// Picture above, title below.
        case pictureTop
        /// Title above, picture below.
        case pictureBottom
        /// Picture across the whole cover, title on a plate.
        case plate
    }

    /// Hand-picked sets that stay calm next to each other on a shelf. No two neighbours share a background family.
    static let palettes: [Palette] = [
        .init(background: Color(hex: 0x1F2A44), first: Color(hex: 0xE9B44C), second: Color(hex: 0xE4572E), ink: Color(hex: 0xF6F1E7)),
        .init(background: Color(hex: 0x24402F), first: Color(hex: 0xE8C547), second: Color(hex: 0x9BC1A0), ink: Color(hex: 0xF3EFE2)),
        .init(background: Color(hex: 0x5A1F26), first: Color(hex: 0xE9A178), second: Color(hex: 0xF3D9B1), ink: Color(hex: 0xFBF3E6)),
        .init(background: Color(hex: 0x0F4C5C), first: Color(hex: 0xF4D58D), second: Color(hex: 0xE36414), ink: Color(hex: 0xF5F0E6)),
        .init(background: Color(hex: 0x3D2645), first: Color(hex: 0xF0A6CA), second: Color(hex: 0xF9C846), ink: Color(hex: 0xF8F1F5)),
        .init(background: Color(hex: 0xC2553B), first: Color(hex: 0xF2E3C6), second: Color(hex: 0x23395B), ink: Color(hex: 0xFFF7EA)),
        .init(background: Color(hex: 0xD9A21B), first: Color(hex: 0x1D2D44), second: Color(hex: 0xF6F0DE), ink: Color(hex: 0x1B1B1B)),
        .init(background: Color(hex: 0xA9B8A0), first: Color(hex: 0x2F3E36), second: Color(hex: 0xE9762B), ink: Color(hex: 0x1E2A24)),
        .init(background: Color(hex: 0xEFE6D5), first: Color(hex: 0x1F3A5F), second: Color(hex: 0xD1495B), ink: Color(hex: 0x1E1E1E)),
        .init(background: Color(hex: 0x14213D), first: Color(hex: 0xFCA311), second: Color(hex: 0xE5E5E5), ink: Color(hex: 0xFFFFFF)),
        .init(background: Color(hex: 0x2A9D8F), first: Color(hex: 0x264653), second: Color(hex: 0xE9C46A), ink: Color(hex: 0x0E2A26)),
        .init(background: Color(hex: 0xE8B4BC), first: Color(hex: 0x3A2D4D), second: Color(hex: 0xB23A48), ink: Color(hex: 0x2B1E2F)),
        .init(background: Color(hex: 0x3C4A57), first: Color(hex: 0xD8E2DC), second: Color(hex: 0xF28F3B), ink: Color(hex: 0xF4F1EA)),
        .init(background: Color(hex: 0x6B705C), first: Color(hex: 0xFFE8D6), second: Color(hex: 0xCB997E), ink: Color(hex: 0xFFF8EF)),
        .init(background: Color(hex: 0x2743B8), first: Color(hex: 0xF4F1DE), second: Color(hex: 0xF2CC8F), ink: Color(hex: 0xFFFFFF)),
        .init(background: Color(hex: 0x232323), first: Color(hex: 0xD7263D), second: Color(hex: 0xF5F0E1), ink: Color(hex: 0xF5F0E1)),
    ]

    let palette: Palette
    let motif: Motif
    let layout: Layout
    let seed: UInt64

    /// The seed alone decides everything; the title, when given, steers the picture and the colours toward
    /// what the book is called (see `CoverMood`). Uses only the fast cached/lexical lookup synchronously.
    init(seed: UInt64, title: String = "", mood: CoverMood? = nil) {
        self.seed = seed
        var random = CoverRandom(seed: seed)
        let resolvedMood = mood ?? (title.isEmpty ? CoverMood() : CoverMood.cachedOrFast(of: title))
        let choices = resolvedMood.palettes ?? Array(Self.palettes.indices)
        palette = Self.palettes[choices[random.pick(choices.count)]]
        let free = Motif.allCases[random.pick(Motif.allCases.count)]
        motif = resolvedMood.motif ?? free
        layout = Layout.allCases[random.pick(Layout.allCases.count)]
    }

    /// Draws the picture into a rectangle. `letter` is used by the monogram.
    func draw(in context: inout GraphicsContext, rect: CGRect, letter: String) {
        var random = CoverRandom(seed: seed ^ 0xA5A5_5A5A)
        var layer = context
        layer.clip(to: Path(rect))
        layer.fill(Path(rect), with: .color(palette.background))
        let w = rect.width, h = rect.height
        func point(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: rect.minX + w * x, y: rect.minY + h * y) }
        let a = palette.first, b = palette.second

        switch motif {
        case .sun:
            // A low sun over bands of land.
            let centre = point(random.range(0.3, 0.7), random.range(0.38, 0.5))
            let radius = w * random.range(0.2, 0.3)
            layer.fill(Path(ellipseIn: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)), with: .color(a))
            let bands = 3 + random.pick(3)
            var top = rect.minY + h * random.range(0.5, 0.6)
            for index in 0..<bands {
                let height = (rect.maxY - top) / Double(bands - index)
                layer.fill(Path(CGRect(x: rect.minX, y: top, width: w, height: height + 1)), with: .color(index % 2 == 0 ? b : a.opacity(0.55)))
                top += height * random.range(0.55, 0.9)
            }
        case .arcs:
            // Rings spreading from one corner.
            let corner = [point(0, 1), point(1, 1), point(0, 0), point(1, 0)][random.pick(4)]
            let count = 4 + random.pick(4)
            let step = max(w, h) * random.range(0.95, 1.2) / Double(count)
            for index in stride(from: count, to: 0, by: -1) {
                let radius = step * Double(index)
                let colour = index % 3 == 0 ? b : (index % 3 == 1 ? a : palette.background)
                layer.fill(Path(ellipseIn: CGRect(x: corner.x - radius, y: corner.y - radius, width: radius * 2, height: radius * 2)), with: .color(colour))
            }
        case .dots:
            // A field of dots that swell toward one spot.
            let columns = 5 + random.pick(4)
            let cell = w / Double(columns)
            let rows = Int(ceil(h / cell))
            let focus = point(random.range(0.1, 0.9), random.range(0.1, 0.9))
            for row in 0..<rows {
                for column in 0..<columns {
                    let centre = CGPoint(x: rect.minX + cell * (Double(column) + 0.5), y: rect.minY + cell * (Double(row) + 0.5))
                    let distance = hypot(centre.x - focus.x, centre.y - focus.y) / max(w, h)
                    let radius = cell * (0.46 - min(distance, 0.85) * 0.42)
                    layer.fill(Path(ellipseIn: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)),
                               with: .color((row + column) % 5 == 0 ? b : a))
                }
            }
        case .rings:
            // Two or three discs overlapping like light through coloured glass.
            for index in 0..<(2 + random.pick(2)) {
                let radius = w * random.range(0.26, 0.42)
                let centre = point(random.range(0.2, 0.8), random.range(0.25, 0.75))
                layer.fill(Path(ellipseIn: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)),
                           with: .color((index % 2 == 0 ? a : b).opacity(0.78)))
            }
        case .stripes:
            // Slanted bands of uneven width.
            let angle = random.range(-0.9, 0.9)
            layer.translateBy(x: rect.midX, y: rect.midY)
            layer.rotate(by: .radians(angle))
            let reach = hypot(w, h)
            var x = -reach
            var index = 0
            while x < reach {
                let width = w * random.range(0.05, 0.2)
                if index % 2 == 0 {
                    layer.fill(Path(CGRect(x: x, y: -reach, width: width, height: reach * 2)), with: .color(index % 4 == 0 ? a : b))
                }
                x += width
                index += 1
            }
        case .waves:
            // Lines of water, each a little out of step with the last.
            let lines = 7 + random.pick(6)
            let amplitude = h * random.range(0.015, 0.045)
            let length = w * random.range(0.35, 0.8)
            for index in 0..<lines {
                let y = rect.minY + h * (Double(index) + 0.7) / Double(lines)
                let phase = random.range(0, .pi * 2)
                var path = Path()
                var x = rect.minX
                path.move(to: CGPoint(x: x, y: y + sin(phase) * amplitude))
                while x <= rect.maxX {
                    x += 2
                    path.addLine(to: CGPoint(x: x, y: y + sin(phase + (x - rect.minX) / length * .pi * 2) * amplitude))
                }
                layer.stroke(path, with: .color(index % 3 == 0 ? b : a), style: StrokeStyle(lineWidth: max(w * 0.022, 1), lineCap: .round))
            }
        case .blocks:
            // Quarter circles and squares on a grid.
            let columns = 2 + random.pick(2)
            let cell = w / Double(columns)
            let rows = Int(ceil(h / cell))
            for row in 0..<rows {
                for column in 0..<columns {
                    let frame = CGRect(x: rect.minX + cell * Double(column), y: rect.minY + cell * Double(row), width: cell, height: cell)
                    let colour = [a, b, palette.background, a.opacity(0.6)][random.pick(4)]
                    switch random.pick(4) {
                    case 0:
                        layer.fill(Path(frame), with: .color(colour))
                    case 1:
                        layer.fill(Path(ellipseIn: frame.insetBy(dx: cell * 0.12, dy: cell * 0.12)), with: .color(colour))
                    default:
                        let corner = [CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.minY),
                                      CGPoint(x: frame.minX, y: frame.maxY), CGPoint(x: frame.maxX, y: frame.maxY)][random.pick(4)]
                        var quarter = layer
                        quarter.clip(to: Path(frame))
                        quarter.fill(Path(ellipseIn: CGRect(x: corner.x - cell, y: corner.y - cell, width: cell * 2, height: cell * 2)), with: .color(colour))
                    }
                }
            }
        case .stars:
            // A moon and a constellation.
            let moon = point(random.range(0.6, 0.82), random.range(0.16, 0.3))
            let radius = w * random.range(0.09, 0.15)
            layer.fill(Path(ellipseIn: CGRect(x: moon.x - radius, y: moon.y - radius, width: radius * 2, height: radius * 2)), with: .color(a))
            layer.fill(Path(ellipseIn: CGRect(x: moon.x - radius * 0.45, y: moon.y - radius * 1.1, width: radius * 2, height: radius * 2)), with: .color(palette.background))
            var points: [CGPoint] = []
            for _ in 0..<(5 + random.pick(4)) { points.append(point(random.range(0.12, 0.88), random.range(0.3, 0.9))) }
            points.sort { $0.x < $1.x }
            var line = Path()
            line.addLines(points)
            layer.stroke(line, with: .color(b.opacity(0.7)), lineWidth: max(w * 0.008, 0.6))
            for (index, star) in points.enumerated() {
                let size = w * (index % 3 == 0 ? 0.034 : 0.02)
                layer.fill(Path(ellipseIn: CGRect(x: star.x - size, y: star.y - size, width: size * 2, height: size * 2)), with: .color(b))
            }
            for _ in 0..<18 {
                let star = point(random.range(0, 1), random.range(0, 1))
                let size = w * 0.006
                layer.fill(Path(ellipseIn: CGRect(x: star.x, y: star.y, width: size, height: size)), with: .color(palette.ink.opacity(0.6)))
            }
        case .ridges:
            // Mountain ridges, one behind another.
            let layers = 3 + random.pick(2)
            for index in 0..<layers {
                let base = 0.35 + 0.5 * Double(index) / Double(layers)
                var path = Path()
                path.move(to: point(0, 1))
                var x = 0.0
                path.addLine(to: point(0, base + random.range(-0.05, 0.08)))
                while x < 1 {
                    x += random.range(0.12, 0.26)
                    path.addLine(to: point(min(x, 1), base + random.range(-0.14, 0.1)))
                }
                path.addLine(to: point(1, 1))
                path.closeSubpath()
                let tone = Double(index + 1) / Double(layers)
                layer.fill(path, with: .color(index % 2 == 0 ? a.opacity(0.35 + 0.65 * tone) : b.opacity(0.35 + 0.65 * tone)))
            }
            let sun = point(random.range(0.2, 0.8), random.range(0.14, 0.26))
            let radius = w * 0.08
            layer.fill(Path(ellipseIn: CGRect(x: sun.x - radius, y: sun.y - radius, width: radius * 2, height: radius * 2)), with: .color(palette.ink.opacity(0.9)))
        case .monogram:
            // The first letter, far too large for the page.
            let size = max(w, h) * random.range(0.95, 1.25)
            let text = Text(letter).font(.system(size: size, weight: .bold, design: .serif)).foregroundStyle(a)
            layer.draw(text, at: point(random.range(0.3, 0.7), random.range(0.4, 0.6)))
            let radius = w * random.range(0.1, 0.16)
            let dot = point(random.range(0.15, 0.85), random.range(0.12, 0.3))
            layer.fill(Path(ellipseIn: CGRect(x: dot.x - radius, y: dot.y - radius, width: radius * 2, height: radius * 2)), with: .color(b))
        }
    }
}

/// A cover drawn for a book that came without one: a picture, the title and the author, set like a real jacket.
/// Sixteen palettes, ten pictures and three layouts, each shaped further by the book's own seed,
/// so every title looks its own and always the same.
struct GeneratedCover: View {
    let title: String
    let author: String
    let seed: UInt64
    var showsText = true
    /// The title is a file name: it is set in the interface font, not as a book's title.
    var untitled = false
    /// The title's mood, worked out by a caller that cannot wait for it (an `ImageRenderer` never runs `.task`).
    var mood: CoverMood? = nil
    @State private var resolved: ResolvedMood?

    private struct ResolvedMood {
        let title: String
        let mood: CoverMood
    }

    var body: some View {
        // A cover is drawn only with its final mood, so it never changes colours or picture after it appears.
        // Until a title that needs the slower semantic step is resolved, only the blank board shows.
        let known = mood ?? (resolved?.title == title ? resolved?.mood : nil) ?? CoverMood.settled(title)
        Group {
            if let known {
                drawn(CoverArt(seed: seed, title: title, mood: known))
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .task(id: title) {
            guard mood == nil, CoverMood.settled(title) == nil else { return }
            let found = await CoverMood.resolve(title)
            if !Task.isCancelled { resolved = ResolvedMood(title: title, mood: found) }
        }
    }

    private func drawn(_ art: CoverArt) -> some View {
        let letter = String(title.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
        return GeometryReader { proxy in
            let size = proxy.size
            let unit = size.width / 100
            let layout = showsText ? art.layout : .plate
            let split: CGFloat = layout == .pictureTop ? 0.6 : 0.4
            let picture: CGRect = switch layout {
            case .pictureTop: CGRect(x: 0, y: 0, width: size.width, height: size.height * split)
            case .pictureBottom: CGRect(x: 0, y: size.height * split, width: size.width, height: size.height * (1 - split))
            case .plate: CGRect(origin: .zero, size: size)
            }
            ZStack(alignment: .topLeading) {
                art.palette.background
                Canvas { context, _ in art.draw(in: &context, rect: picture, letter: letter) }
                if showsText {
                    switch layout {
                    case .pictureTop:
                        words(unit: unit, ink: art.palette.ink, titleFirst: true)
                            .frame(width: size.width, height: size.height * (1 - split), alignment: .topLeading)
                            .offset(y: size.height * split)
                    case .pictureBottom:
                        words(unit: unit, ink: art.palette.ink, titleFirst: false)
                            .frame(width: size.width, height: size.height * split, alignment: .topLeading)
                    case .plate:
                        words(unit: unit, ink: art.palette.ink, titleFirst: true)
                            .frame(width: size.width * 0.78, alignment: .topLeading)
                            .background(art.palette.background)
                            .offset(x: size.width * 0.11, y: size.height * 0.56)
                    }
                }
            }
        }
    }

    private func words(unit: CGFloat, ink: Color, titleFirst: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3 * unit) {
            if !titleFirst, !author.isEmpty { authorLine(unit: unit, ink: ink) }
            Text(title)
                .font(.system(size: 11.5 * unit, weight: .medium, design: untitled ? .default : .serif))
                .lineSpacing(-1 * unit)
                .lineLimit(4)
                .minimumScaleFactor(0.6)
                .foregroundStyle(ink)
            if titleFirst, !author.isEmpty { authorLine(unit: unit, ink: ink) }
        }
        // At the top of the cover the words keep clear of the status ribbon in the corner.
        .padding(.init(top: 8 * unit, leading: 10 * unit, bottom: 8 * unit, trailing: (titleFirst ? 8 : 27) * unit))
    }

    private func authorLine(unit: CGFloat, ink: Color) -> some View {
        Text(author).font(.system(size: 5.6 * unit, weight: .medium)).lineLimit(2).foregroundStyle(ink.opacity(0.82))
    }
}

/// The motif and palettes a title suggests for its generated cover, derived on the device.
nonisolated struct CoverMood: Equatable, Sendable, Codable {
    var motif: CoverArt.Motif?
    /// Indexes into `CoverArt.palettes` that fit the title, or nil for any.
    var palettes: [Int]?

    /// Everyday words for each picture: English, East Slavic, German, French, Spanish, Italian, Polish,
    /// Portuguese, and single characters for Chinese and Japanese. Adding a language is adding words here.
    private static let motifWords: [(CoverArt.Motif, [String])] = [
        (.waves, ["sea", "river", "water", "ocean", "rain", "harbor", "harbour", "ferry", "lake", "wave",
                  "море", "річка", "ріка", "вода", "океан", "дощ", "гавань", "озеро", "хвиля", "река", "дождь", "волна",
                  "meer", "fluss", "wasser", "ozean", "regen", "hafen", "welle", "mer", "rivière", "fleuve", "eau", "océan", "pluie", "vague",
                  "mar", "río", "agua", "océano", "lluvia", "puerto", "lago", "ola", "mare", "fiume", "acqua", "oceano", "pioggia", "onda",
                  "morze", "rzeka", "woda", "deszcz", "jezioro", "fala", "rio", "água", "chuva", "海", "河", "川", "水", "雨", "湖", "波"]),
        (.stars, ["night", "moon", "star", "dream", "space", "orbit", "sky",
                  "ніч", "місяць", "зірка", "зоря", "сон", "космос", "небо", "ночь", "луна", "звезда", "орбита",
                  "nacht", "mond", "stern", "traum", "himmel", "nuit", "lune", "étoile", "rêve", "ciel",
                  "noche", "luna", "estrella", "sueño", "cielo", "notte", "stella", "sogno",
                  "noc", "księżyc", "gwiazda", "sen", "niebo", "noite", "lua", "estrela", "sonho", "céu", "夜", "月", "星", "夢", "梦", "空", "宇"]),
        (.ridges, ["mountain", "road", "north", "journey", "forest", "hill", "valley",
                   "гора", "дорога", "північ", "шлях", "ліс", "пагорб", "долина", "север", "путь", "лес", "холм",
                   "berg", "straße", "norden", "reise", "wald", "tal", "weg", "montagne", "route", "nord", "voyage", "forêt", "colline", "vallée",
                   "montaña", "camino", "norte", "viaje", "bosque", "valle", "montagna", "strada", "viaggio", "bosco",
                   "góra", "droga", "północ", "podróż", "las", "dolina", "montanha", "estrada", "viagem", "floresta", "vale",
                   "山", "路", "道", "北", "旅", "森", "林", "谷"]),
        (.sun, ["sun", "summer", "morning", "desert", "day", "field", "dawn",
                "сонце", "літо", "ранок", "пустеля", "день", "поле", "світанок", "солнце", "лето", "утро", "пустыня", "рассвет",
                "sonne", "sommer", "morgen", "wüste", "tag", "feld", "soleil", "été", "matin", "désert", "jour", "champ", "aube",
                "sol", "verano", "mañana", "desierto", "día", "campo", "alba", "sole", "estate", "mattina", "deserto", "giorno",
                "słońce", "lato", "poranek", "pustynia", "dzień", "pole", "świt", "verão", "manhã", "dia", "日", "陽", "阳", "夏", "朝", "砂", "野"]),
        (.blocks, ["city", "house", "room", "machine", "clock", "street", "tower",
                   "місто", "дім", "будинок", "кімната", "машина", "годинник", "вулиця", "вежа", "город", "дом", "комната", "часы", "улица", "башня",
                   "stadt", "haus", "zimmer", "maschine", "uhr", "turm", "ville", "maison", "chambre", "horloge", "rue", "tour",
                   "ciudad", "casa", "cuarto", "máquina", "reloj", "calle", "torre", "città", "stanza", "macchina", "orologio",
                   "miasto", "dom", "pokój", "maszyna", "zegar", "ulica", "wieża", "cidade", "quarto", "relógio", "rua",
                   "城", "市", "家", "室", "街", "塔", "機", "机"]),
        (.dots, ["garden", "flower", "honey", "orchard", "seed", "bee",
                 "сад", "квітка", "мед", "насіння", "бджола", "цветок", "мёд", "семя", "пчела",
                 "garten", "blume", "honig", "biene", "jardin", "fleur", "miel", "abeille", "graine",
                 "jardín", "flor", "abeja", "semilla", "giardino", "fiore", "miele", "ape", "seme",
                 "ogród", "kwiat", "miód", "pszczoła", "jardim", "mel", "abelha", "花", "園", "园", "蜜", "蜂", "種"]),
        (.rings, ["glass", "light", "love", "heart", "mirror", "lantern",
                  "скло", "світло", "любов", "кохання", "серце", "дзеркало", "ліхтар", "стекло", "свет", "любовь", "сердце", "зеркало", "фонарь",
                  "glas", "licht", "liebe", "herz", "spiegel", "laterne", "verre", "lumière", "amour", "cœur", "miroir", "lanterne",
                  "vidrio", "luz", "amor", "corazón", "espejo", "vetro", "luce", "amore", "cuore", "specchio", "lanterna",
                  "szkło", "światło", "miłość", "serce", "lustro", "vidro", "coração", "espelho", "光", "愛", "爱", "心", "鏡", "镜", "灯"]),
        (.stripes, ["war", "iron", "fire", "storm", "blood", "sword", "smoke",
                    "війна", "залізо", "вогонь", "буря", "кров", "меч", "дим", "война", "железо", "огонь", "кровь", "дым",
                    "krieg", "eisen", "feuer", "sturm", "blut", "schwert", "rauch", "guerre", "fer", "feu", "tempête", "sang", "épée", "fumée",
                    "guerra", "hierro", "fuego", "tormenta", "sangre", "espada", "humo", "ferro", "fuoco", "tempesta", "sangue", "spada", "fumo",
                    "wojna", "żelazo", "ogień", "burza", "krew", "miecz", "dym", "fogo", "tempestade", "戦", "战", "鉄", "铁", "火", "嵐", "血", "剣", "剑", "煙"]),
        (.arcs, ["music", "silence", "time", "song", "letter", "memory",
                 "музика", "тиша", "час", "пісня", "лист", "пам'ять", "музыка", "тишина", "время", "песня", "письмо", "память",
                 "musik", "stille", "zeit", "lied", "brief", "musique", "temps", "chanson", "lettre", "mémoire",
                 "música", "silencio", "tiempo", "canción", "carta", "memoria", "musica", "silenzio", "tempo", "canzone", "lettera",
                 "muzyka", "cisza", "czas", "pieśń", "list", "pamięć", "silêncio", "canção", "memória", "音", "歌", "時", "时", "静", "記", "记", "信"]),
    ]
    private static let cold = ["winter", "snow", "ice", "north", "night", "sea", "frost", "blue",
                               "зима", "сніг", "лід", "північ", "ніч", "мороз", "синій", "зимовий", "снег", "лёд", "лед", "север", "ночь", "синий",
                               "schnee", "eis", "nord", "nacht", "blau", "hiver", "neige", "glace", "nuit", "bleu",
                               "invierno", "nieve", "hielo", "noche", "azul", "inverno", "neve", "ghiaccio", "notte", "blu",
                               "zima", "śnieg", "lód", "noc", "mróz", "gelo", "noite", "冬", "雪", "氷", "冰", "北", "夜", "青"]
    private static let warm = ["sun", "fire", "honey", "summer", "desert", "autumn", "gold", "blood",
                               "сонце", "вогонь", "мед", "літо", "пустеля", "осінь", "золото", "кров", "солнце", "огонь", "мёд", "лето", "пустыня", "осень", "кровь",
                               "sonne", "feuer", "honig", "sommer", "wüste", "herbst", "blut", "soleil", "feu", "miel", "été", "désert", "automne", "sang",
                               "sol", "fuego", "verano", "desierto", "otoño", "oro", "sangre", "sole", "fuoco", "miele", "estate", "autunno", "sangue",
                               "słońce", "ogień", "miód", "lato", "jesień", "złoto", "krew", "fogo", "verão", "outono", "ouro",
                               "陽", "火", "蜜", "夏", "砂", "秋", "金"]
    private static let coldPalettes = [0, 3, 9, 10, 12, 14]
    private static let warmPalettes = [2, 5, 6, 11, 13, 15]

    private static let maxCacheEntries = 2_000
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: CoverMood] = [:]
    nonisolated(unsafe) private static var cacheOrder: [String] = []

    private static func store(_ mood: CoverMood, for title: String) {
        if cache[title] == nil {
            if cacheOrder.count >= maxCacheEntries {
                let dropCount = maxCacheEntries / 4
                for old in cacheOrder.prefix(dropCount) { cache[old] = nil }
                cacheOrder.removeFirst(dropCount)
            }
            cacheOrder.append(title)
        }
        cache[title] = mood
    }

    /// Instant synchronous lookup for `View.body` and animations: checks the bounded cache first, then the fast
    /// lexical word list, never touching `NLLanguageRecognizer` or `NLEmbedding` on `@MainActor`.
    static func cachedOrFast(of title: String) -> CoverMood {
        guard !title.isEmpty else { return CoverMood() }
        lock.lock()
        loadSavedIfNeeded()
        if let known = cache[title] {
            lock.unlock()
            return known
        }
        lock.unlock()
        let fast = lexical(title)
        if fast.done {
            lock.lock()
            store(fast.mood, for: title)
            lock.unlock()
        }
        return fast.mood
    }

    /// The final mood when it is known without the semantic step: cached (also from an earlier launch), or
    /// decided by the word list alone. Nil while the title still waits for `resolve`.
    static func settled(_ title: String) -> CoverMood? {
        guard !title.isEmpty else { return CoverMood() }
        lock.lock()
        loadSavedIfNeeded()
        if let known = cache[title] {
            lock.unlock()
            return known
        }
        lock.unlock()
        let fast = lexical(title)
        guard fast.done else { return nil }
        lock.lock()
        store(fast.mood, for: title)
        lock.unlock()
        return fast.mood
    }

    /// Resolves semantic `NLEmbedding` fallback off `@MainActor` and caches the result.
    static func resolve(_ title: String) async -> CoverMood {
        await Task.detached(priority: .utility) { of(title) }.value
    }

    static func of(_ title: String) -> CoverMood {
        lock.lock()
        loadSavedIfNeeded()
        if let known = cache[title] {
            lock.unlock()
            return known
        }
        lock.unlock()
        let fast = lexical(title)
        let mood = fast.done ? fast.mood : read(title)
        lock.lock()
        store(mood, for: title)
        // Only the slow semantic answers are worth keeping for the next launch.
        if !fast.done {
            slow[title] = mood
            if slow.count > maxCacheEntries { slow.remove(at: slow.startIndex) }
            scheduleSave()
        }
        lock.unlock()
        return mood
    }

    // MARK: Kept between launches

    /// Moods that took the semantic step, so a cover drawn at the next launch is final from its first frame.
    private static var savedFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "CoverMoods.json")
    }
    nonisolated(unsafe) private static var slow: [String: CoverMood] = [:]
    nonisolated(unsafe) private static var loadedSaved = false
    nonisolated(unsafe) private static var saveScheduled = false

    /// Called with `lock` held.
    private static func loadSavedIfNeeded() {
        guard !loadedSaved else { return }
        loadedSaved = true
        guard let data = try? Data(contentsOf: savedFile),
              let saved = try? JSONDecoder().decode([String: CoverMood].self, from: data) else { return }
        slow = saved
        for (title, mood) in saved where cache[title] == nil { store(mood, for: title) }
    }

    /// Called with `lock` held. Many titles resolve together as the shelf scrolls, so they are written at once.
    private static func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        Task.detached(priority: .background) {
            try? await Task.sleep(for: .seconds(2))
            let snapshot = lock.withLock {
                saveScheduled = false
                return slow
            }
            try? JSONEncoder().encode(snapshot).write(to: savedFile, options: .atomic)
        }
    }

    /// True when a title word is the listed word or a form of it: the same beginning, a different ending.
    /// A single Chinese or Japanese character counts wherever it stands in the title.
    static func matches(_ words: [String], whole title: String, _ entry: String) -> Bool {
        if entry.count == 1 { return title.contains(entry) }
        let stem = entry.count >= 5 ? String(entry.dropLast(entry.count >= 7 ? 2 : 1)) : entry
        return words.contains { word in
            word == entry || (entry.count >= 5 && word.hasPrefix(stem) && word.count <= entry.count + 3)
        }
    }

    private static func lexical(_ title: String) -> (mood: CoverMood, words: [String], done: Bool) {
        var mood = CoverMood()
        let lowered = title.lowercased()
        let words = lowered.split { !$0.isLetter && $0 != "'" }.map(String.init)
        guard !words.isEmpty else { return (mood, [], true) }
        func listed(_ entries: [String]) -> Int { entries.reduce(0) { $0 + (matches(words, whole: lowered, $1) ? 1 : 0) } }
        let counted = motifWords.map { ($0.0, listed($0.1)) }.max { $0.1 < $1.1 }
        if let counted, counted.1 > 0 { mood.motif = counted.0 }
        let coldCount = listed(cold), warmCount = listed(warm)
        if coldCount != warmCount { mood.palettes = coldCount > warmCount ? coldPalettes : warmPalettes }
        return (mood, words, mood.motif != nil && mood.palettes != nil)
    }

    private static func read(_ title: String) -> CoverMood {
        let fast = lexical(title)
        var mood = fast.mood
        if fast.done { return mood }
        let words = fast.words

        // 2. Meaning, where the system knows the language's words.
        let recogniser = NLLanguageRecognizer()
        recogniser.processString(title)
        guard let language = recogniser.dominantLanguage, let embedding = NLEmbedding.wordEmbedding(for: language) else { return mood }
        func nearest(_ entries: [String]) -> Double {
            var best = 2.0
            for word in words where word.count > 2 {
                for entry in entries where embedding.contains(entry) {
                    best = min(best, embedding.distance(between: word, and: entry, distanceType: .cosine))
                }
            }
            return best
        }
        // Only a clear likeness counts; otherwise every title would be pushed into the same few pictures.
        if mood.motif == nil, let close = motifWords.map({ ($0.0, nearest($0.1)) }).min(by: { $0.1 < $1.1 }), close.1 < 0.82 {
            mood.motif = close.0
        }
        if mood.palettes == nil {
            let coldness = nearest(cold), warmth = nearest(warm)
            if min(coldness, warmth) < 0.8 { mood.palettes = coldness < warmth ? coldPalettes : warmPalettes }
        }
        return mood
    }
}
