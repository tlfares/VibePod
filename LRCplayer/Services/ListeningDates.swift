import Foundation

/// The dates someone listened to songs in, as their words say it: "pendant
/// l'été 2023", "in June 2024", "l'an dernier", "les plus écoutés de 2022".
/// A bare year is one of listening only next to a word about listening;
/// otherwise it's when the songs came out.
struct ListeningDates: Equatable, Sendable {
    var from: Date
    /// The last day, included.
    var to: Date
    /// "Été 2023", in the language of the request.
    var title: String
    /// What was read, as normalized.
    var words: String

    private static let seasons: [(words: String, french: String, english: String, month: Int)] = [
        ("printemps|spring", "Printemps", "Spring", 3),
        ("ete|summer", "Été", "Summer", 6),
        ("automne|autumn|fall", "Automne", "Autumn", 9),
        ("hiver|winter", "Hiver", "Winter", 12),
    ]
    private static let months: [(words: String, french: String, english: String)] = [
        ("janvier|january", "Janvier", "January"), ("fevrier|february", "Février", "February"), ("mars|march", "Mars", "March"),
        ("avril|april", "Avril", "April"), ("mai|may", "Mai", "May"), ("juin|june", "Juin", "June"),
        ("juillet|july", "Juillet", "July"), ("aout|august", "Août", "August"), ("septembre|september", "Septembre", "September"),
        ("octobre|october", "Octobre", "October"), ("novembre|november", "Novembre", "November"), ("decembre|december", "Décembre", "December"),
    ]

    /// `text`: normalized (no accents, no punctuation).
    init?(in text: String, now: Date = Date(), calendar: Calendar = .current) {
        func match(_ pattern: String) -> (words: String, groups: [String?])? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let found = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let whole = Range(found.range, in: text) else { return nil }
            let groups = (1..<max(1, found.numberOfRanges)).map { Range(found.range(at: $0), in: text).map { String(text[$0]) } }
            return (String(text[whole]).trimmingCharacters(in: .whitespaces), groups)
        }
        func day(_ year: Int, _ month: Int) -> Date { calendar.date(from: DateComponents(year: year, month: month, day: 1)) ?? now }
        func months(_ start: Date, _ count: Int) -> (Date, Date) {
            let next = calendar.date(byAdding: .month, value: count, to: start) ?? start
            return (start, calendar.date(byAdding: .day, value: -1, to: next) ?? start)
        }
        let isReleased = match(#"\b(sortie?s?|parus?|released?|came out|annees|decennies?|decades?|hits|classiques)\b"#) != nil
        guard !isReleased else { return nil }
        let year = calendar.component(.year, from: now)
        // "Pendant l'été": the small words before go with it.
        let lead = #"\b(?:(?:pendant|durant|lors|en|au|a|de|du|d|in|during|over|from|of|for|the|le|l|mois|month) ?)*"#

        func single(_ date: Date, _ title: String, _ words: String) {
            from = calendar.startOfDay(for: date); to = from; self.title = title; self.words = words
        }
        (from, to, title, words) = (now, now, "", "")
        // One day.
        if let found = match(#"\b(?:avant hier|day before yesterday)\b"#) { single(calendar.date(byAdding: .day, value: -2, to: now) ?? now, "Avant-hier", found.words); return }
        if let found = match(#"\b(?:hier(?: soir| matin)?|yesterday|last night)\b"#) { single(calendar.date(byAdding: .day, value: -1, to: now) ?? now, found.words.hasPrefix("hier") ? "Hier" : "Yesterday", found.words); return }
        if let found = match(#"\b(?:aujourdhui|aujourd hui|ce matin|ce soir|today|this morning|tonight)\b"#) { single(now, found.words.contains("t") && !found.words.hasPrefix("a") && !found.words.hasPrefix("c") ? "Today" : "Aujourd’hui", found.words); return }
        for (index, month) in Self.months.enumerated() {
            let french = match("\\b(?:\(month.words.split(separator: "|")[0]))\\b") != nil
            guard let found = match("\\b(?:(?:le|du|on|the) )?([0-3]?\\d)(?:er|st|nd|rd|th)? (?:of )?(?:\(month.words))(?: (20\\d\\d))?\\b")
                    ?? match("\\b(?:on )?(?:\(month.words)) (?:the )?([0-3]?\\d)(?:st|nd|rd|th)?(?: (20\\d\\d))?\\b"),
                  let number = found.groups[0]?.intValue, (1...31).contains(number) else { continue }
            var value = found.groups[1]?.intValue ?? year
            func date(_ year: Int) -> Date { calendar.date(from: DateComponents(year: year, month: index + 1, day: number)) ?? now }
            if found.groups[1] == nil, date(value) > now { value -= 1 }
            single(date(value), french ? "\(number) \(month.french.lowercased()) \(value)" : "\(month.english) \(number), \(value)", found.words)
            return
        }
        // Days with a name.
        let feasts: [(pattern: String, month: Int, day: Int, french: String, english: String)] = [
            ("(?:reveillon de noel|christmas eve)", 12, 24, "Réveillon de Noël", "Christmas Eve"), ("(?:noel|christmas|xmas)", 12, 25, "Noël", "Christmas"),
            ("(?:nouvel an|jour de l an|new year s? ?day|new years?)", 1, 1, "Nouvel An", "New Year’s Day"), ("halloween", 10, 31, "Halloween", "Halloween"),
            ("(?:saint valentin|st valentin|valentine s? ?day|valentines)", 2, 14, "Saint-Valentin", "Valentine’s Day"),
        ]
        for feast in feasts {
            guard let found = match("\\b(?:a |le |au |on |at )?\(feast.pattern)(?: (?:de )?(?:(20\\d\\d)|(?:de )?(l ?an dernier|l ?annee derniere|last year)))?\\b") else { continue }
            func date(_ year: Int) -> Date { calendar.date(from: DateComponents(year: year, month: feast.month, day: feast.day)) ?? now }
            let past = date(year) > now ? year - 1 : year
            let value = found.groups[0]?.intValue ?? (found.groups[1] != nil ? year - 1 : past)
            let french = Locale.preferredLanguages.first?.hasPrefix("fr") == true || found.words.range(of: "noel|nouvel|jour|valentin$|dernier", options: .regularExpression) != nil
            single(date(value), "\(french ? feast.french : feast.english) \(value)", found.words)
            return
        }
        // "Il y a un an": around this day, back then.
        if let found = match(#"\b(?:il )?y ?a (un|une|\d+) (ans?|annees?|mois|semaines?|jours?)\b|\b(an?|one|\d+) (years?|months?|weeks?|days?) ago\b"#),
           let amount = found.groups[0] ?? found.groups[2], let unit = found.groups[1] ?? found.groups[3] {
            let count = Int(amount) ?? 1
            let french = found.groups[0] != nil
            let component: Calendar.Component = unit.hasPrefix("an") || unit.hasPrefix("y") ? .year : unit.hasPrefix("mo") ? .month : unit.hasPrefix("j") || unit.hasPrefix("d") ? .day : .weekOfYear
            let day = calendar.startOfDay(for: calendar.date(byAdding: component, value: -count, to: now) ?? now)
            let margin = component == .year ? 15 : component == .month ? 7 : component == .weekOfYear ? 3 : 0
            from = calendar.date(byAdding: .day, value: -margin, to: day) ?? day
            to = calendar.date(byAdding: .day, value: margin, to: day) ?? day
            title = french ? "Il y a \(amount) \(unit == "annees" ? "ans" : unit)" : "\(count) \(unit) ago"
            words = found.words
            return
        }
        if let found = match(#"\b(?:le |du |au )?mois (?:dernier|passe)\b|\blast month\b"#) {
            let start = calendar.date(byAdding: .month, value: -1, to: day(year, calendar.component(.month, from: now))) ?? now
            (from, to) = months(start, 1)
            let month = Self.months[calendar.component(.month, from: start) - 1]
            (title, words) = ("\(found.words.contains("month") ? month.english : month.french) \(calendar.component(.year, from: start))", found.words)
            return
        }

        for season in Self.seasons {
            let french = match("\\b(?:l|d)?(?:\(season.words.split(separator: "|")[0]))\\b") != nil
            let name = french ? season.french : season.english
            // The winter of a year is the one it starts in: December before.
            func start(_ year: Int) -> Date { day(season.month == 12 ? year - 1 : year, season.month) }
            if let found = match("\(lead)(?:l|d)?(?:\(season.words)) (?:de |of |d )?(20\\d\\d)\\b"), let value = found.groups.first??.intValue {
                (from, to) = months(start(value), 3)
                (title, words) = ("\(name) \(value)", found.words)
                return
            }
            let past = match("\(lead)(?:l|d)?(?:\(season.words)) (?:dernier|passe)\\b|\(lead)last (?:\(season.words))\\b")
            if let found = past ?? match("\\b(?:cet|cette|ce|this) (?:\(season.words))\\b") {
                var value = year + 1
                while past == nil ? start(value) > now : months(start(value), 3).1 >= now { value -= 1 }
                (from, to) = months(start(value), 3)
                (title, words) = ("\(name) \(value)", found.words)
                return
            }
        }
        for (index, month) in Self.months.enumerated() {
            let french = match("\\b(?:d)?(?:\(month.words.split(separator: "|")[0]))\\b") != nil
            let name = french ? month.french : month.english
            if let found = match("\(lead)d?(?:\(month.words)) (?:de |of )?(20\\d\\d)\\b"), let value = found.groups.first??.intValue {
                (from, to) = months(day(value, index + 1), 1)
                (title, words) = ("\(name) \(value)", found.words)
                return
            }
            if let found = match("\\b(?:en|in|during|pendant|au mois de?|last) ?(?:\(month.words))\\b|\\b(?:\(month.words)) dernier\\b") {
                let value = day(year, index + 1) > now ? year - 1 : year
                (from, to) = months(day(value, index + 1), 1)
                (title, words) = ("\(name) \(value)", found.words)
                return
            }
        }

        guard match(#"\b(ecoutee?s?|ecoutais|ecoutait|ecoute|jouee?s|played|listened|listening|listen|top|favoris|favorites?|favourites?|preferee?s?)\b"#) != nil else { return nil }
        if let found = match(#"\b(?:pendant |en |de )?(?:l ?annee (?:derniere|passee)|l ?an (?:dernier|passe)|last year)\b"#) {
            (from, to) = months(day(year - 1, 1), 12)
            (title, words) = (String(year - 1), found.words)
            return
        }
        if let found = match("\(lead)(20\\d\\d) (?:a|au|to|et|and) (20\\d\\d)\\b"), let first = found.groups[0]?.intValue, let last = found.groups[1]?.intValue, first <= last {
            (from, to) = (day(first, 1), months(day(last, 1), 12).1)
            (title, words) = ("\(first)–\(last)", found.words)
            return
        }
        if let found = match(#"\b(?:depuis|since) (20\d\d)\b"#), let value = found.groups[0]?.intValue {
            (from, to) = (day(value, 1), now)
            (title, words) = ("\(value)–\(year)", found.words)
            return
        }
        if match(#"\b(avant|before|apres|after) 20\d\d\b"#) == nil,
           let found = match("\(lead)(20\\d\\d)\\b"), let value = found.groups[0]?.intValue, value <= year {
            (from, to) = months(day(value, 1), 12)
            (title, words) = (String(value), found.words)
            return
        }
        return nil
    }
}

extension ListeningDates {
    private init(_ from: Date, _ to: Date, _ title: String) {
        (self.from, self.to, self.title, words) = (from, to, title, "")
    }

    /// "Cette année", "l'année dernière", "2022" in a question: calendar years.
    init?(calendarYearIn text: String, now: Date = Date(), calendar: Calendar = .current) {
        func has(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        let year = calendar.component(.year, from: now)
        let today = calendar.startOfDay(for: now)
        let french = !has(#"\bthis\b"#)
        if has(#"\b(ce mois( ci)?|this month)\b"#), let from = calendar.dateInterval(of: .month, for: now)?.start {
            self = ListeningDates(from, today, french ? "Ce mois-ci" : "This month")
            return
        }
        if has(#"\b(cette semaine|this week)\b"#), let from = calendar.date(byAdding: .day, value: -6, to: today) {
            self = ListeningDates(from, today, french ? "7 derniers jours" : "Last 7 days")
            return
        }
        let value: Int
        if has(#"\b(cette annee|this year)\b"#) { value = year }
        else if has(#"\b(l ?annee (derniere|passee)|l ?an (dernier|passe)|last year)\b"#) { value = year - 1 }
        else { return nil }
        guard let dates = Self.year(value, now: now, calendar: calendar) else { return nil }
        self = dates
    }

    private static func year(_ value: Int, now: Date = Date(), calendar: Calendar = .current) -> ListeningDates? {
        guard let from = calendar.date(from: DateComponents(year: value, month: 1, day: 1)),
              let last = calendar.date(from: DateComponents(year: value, month: 12, day: 31)), from <= now else { return nil }
        return ListeningDates(from, min(last, calendar.startOfDay(for: now)), String(value))
    }

    /// The year in the title, when there's only one.
    private var titleYear: (range: Range<String.Index>, value: Int)? {
        guard let range = title.range(of: #"20\d\d"#, options: .regularExpression), let value = Int(title[range]),
              title[range.upperBound...].range(of: #"20\d\d"#, options: .regularExpression) == nil else { return nil }
        return (range, value)
    }

    /// The same season, month or day of another year: "2023 alors" after
    /// summer 2021 is that summer.
    func moved(to year: Int, calendar: Calendar = .current) -> ListeningDates? {
        guard let (range, old) = titleYear else { return Self.year(year) }
        guard let from = calendar.date(byAdding: .year, value: year - old, to: from),
              // From the day after, so the end of February stays one.
              let after = calendar.date(byAdding: .day, value: 1, to: to).flatMap({ calendar.date(byAdding: .year, value: year - old, to: $0) }),
              let to = calendar.date(byAdding: .day, value: -1, to: after) else { return nil }
        return ListeningDates(from, to, title.replacingCharacters(in: range, with: String(year)))
    }

    /// "La veille", "l'été d'avant", "the year before": told from these dates.
    func shifted(by text: String, calendar: Calendar = .current) -> ListeningDates? {
        func has(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        func moved(_ component: Calendar.Component, _ value: Int) -> ListeningDates? {
            guard let from = calendar.date(byAdding: component, value: value, to: from), let to = calendar.date(byAdding: component, value: value, to: to) else { return nil }
            let french = Locale(identifier: has(#"\b(before|after|previous|next)\b"#) ? "en_US" : "fr_FR")
            let style = Date.FormatStyle(locale: french).day().month(.wide).year()
            return ListeningDates(from, to, calendar.isDate(from, inSameDayAs: to) ? from.formatted(style) : "\(from.formatted(style)) – \(to.formatted(style))")
        }
        if has(#"\b(la veille|the day before|le jour (d ?avant|precedent))\b"#) { return moved(.day, -1) }
        if has(#"\b(le lendemain|the day after|the next day|le jour (d ?apres|suivant))\b"#) { return moved(.day, 1) }
        let back = has(#"\b(d ?avant|avant|before|precedente?|previous)\b"#), forward = has(#"\b(d ?apres|apres|after|suivante?|next)\b"#)
        // "Avant 2010" is a year of release, not a step back.
        guard back || forward, !has(#"\b(avant|before|apres|after) (20|19)\d\d\b"#) else { return nil }
        let step = back ? -1 : 1
        if has(#"\b(semaine|week)\b"#) { return moved(.day, 7 * step) }
        if has(#"\b(mois|month)\b"#) { return moved(.month, step) }
        if calendar.isDate(from, inSameDayAs: to), !has(#"(annee|\ban\b|year)"#) { return moved(.day, step) }
        guard let value = titleYear?.value else { return moved(.year, step) }
        return self.moved(to: value + step)
    }

    /// "L'hiver aussi" after summer 2025: that year's.
    static func season(in text: String, sameYearAs other: ListeningDates) -> ListeningDates? {
        guard let year = other.titleYear?.value, text.range(of: #"20\d\d"#, options: .regularExpression) == nil else { return nil }
        for season in seasons {
            for (index, word) in season.words.split(separator: "|").enumerated() where text.range(of: "\\bl?(\(word))\\b", options: .regularExpression) != nil {
                // "Été" is also "been"; "fall", a verb.
                if word == "ete", text.range(of: #"\b(l ?ete|cet ete|d ?ete|en ete)\b|^ete\b"#, options: .regularExpression) == nil { continue }
                return ListeningDates(in: index == 0 ? "\(word) \(year)" : "\(word) \(year)")
            }
        }
        for month in months {
            for word in month.words.split(separator: "|") where word != "may" && word != "march" && text.range(of: "\\b\(word)\\b", options: .regularExpression) != nil {
                return ListeningDates(in: "\(word) \(year)")
            }
        }
        return nil
    }
}

private extension String {
    var intValue: Int? { Int(self) }
}
