import Foundation

/// Text-message spelling written out ("mtn" → "maintenant"): neither the
/// parser nor the small on-device model reads it.
enum AssistantSlang {
    private static let words: [String: String] = [
        "mtn": "maintenant", "mnt": "maintenant", "maintenan": "maintenant", "mtnt": "maintenant",
        "pk": "pourquoi", "pq": "pourquoi", "pkoi": "pourquoi", "prk": "pourquoi", "prq": "pourquoi",
        "pr": "pour", "ds": "dans", "ac": "avec", "avk": "avec", "avc": "avec", "bcp": "beaucoup", "tt": "tout", "ts": "tous", "tte": "toute", "ttes": "toutes",
        "qd": "quand", "qq": "quelques", "qqch": "quelque chose", "qqun": "quelqu’un", "qlq": "quelques",
        "jsp": "je sais pas", "jpp": "j’en peux plus", "jveux": "je veux", "jvx": "je veux", "jvoulais": "je voulais", "jvoudrais": "je voudrais", "jpense": "je pense",
        "jpeux": "je peux", "jsuis": "je suis", "chui": "je suis", "chuis": "je suis", "jai": "j’ai", "jecoute": "j’écoute", "jecoutais": "j’écoutais", "jlai": "je l’ai", "jaime": "j’aime",
        "stp": "s’il te plaît", "svp": "s’il vous plaît", "stv": "si tu veux", "tkt": "t’inquiète", "dsl": "désolé", "nn": "non", "nan": "non", "ouais": "oui", "ui": "oui",
        "c": "c’est", "cest": "c’est", "ct": "c’était", "cetait": "c’était", "g": "j’ai", "ya": "il y a", "yavait": "il y avait", "ke": "que", "ki": "qui", "koi": "quoi",
        "vrm": "vraiment", "vrmt": "vraiment", "mm": "même", "mem": "même", "pdt": "pendant", "pdnt": "pendant", "tjrs": "toujours", "tjr": "toujours", "jms": "jamais",
        "vazy": "vas-y", "vasy": "vas-y", "bjr": "bonjour", "slt": "salut", "cc": "coucou", "auj": "aujourd’hui", "ajd": "aujourd’hui", "dernierement": "dernièrement",
        "msk": "musiques", "zik": "musique", "zic": "musique", "ptet": "peut-être", "ptetre": "peut-être", "pls": "please", "plz": "please", "thx": "thanks", "u": "you", "ur": "your", "abt": "about", "rn": "right now", "smth": "something",
    ]

    static func expanding(_ text: String) -> String {
        let pieces = text.split(separator: " ", omittingEmptySubsequences: false)
        return pieces.enumerated().map { index, piece -> String in
            let word = piece.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?…"))
            // Capitals in the middle are a name ("PR", "AC").
            guard !word.isEmpty, word.dropFirst().allSatisfy({ !$0.isUppercase }), let full = words[AssistantText.normalize(word)] else { return String(piece) }
            // A lone letter at the end is one ("Vitamin C").
            if word.count == 1, index == pieces.count - 1 || word != word.lowercased() && index > 0 { return String(piece) }
            return piece.replacingOccurrences(of: word, with: full)
        }.joined(separator: " ")
    }
}
