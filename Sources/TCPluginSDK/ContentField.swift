import Foundation

/// Identifies a content-plugin column (Phase 4); reserved now so VFSEntry's shape is stable.
public struct FieldID: Hashable, Codable, Sendable, RawRepresentable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// One resolved content-field value. The cases mirror the WDX field types a
/// plugin may declare (`ft_string`, `ft_numeric_32/64`, `ft_numeric_floating`,
/// `ft_boolean`, `ft_datetime`) — a fractional value like megapixels or an
/// aperture, and a yes/no like "has transparency", cannot be told honestly as
/// text: sorting and searching need the underlying number.
public enum FieldValue: Hashable, Codable, Sendable {
    case text(String)
    case number(Int64)
    /// Carries an optional display string (WDX lets a floating field append
    /// one) so "12.2 MP" shows while 12.2 drives sort and comparison.
    case decimal(Double, display: String? = nil)
    case boolean(Bool)
    case date(Date)
}

/// Wire DTO for one resolved content-field value (`content.value`).
public struct FieldValueDTO: Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case text, number, decimal, boolean, date }
    public var kind: Kind
    public var text: String?
    public var number: Int64?
    public var decimal: Double?
    public var boolean: Bool?
    public var date: Date?
    /// Optional display string for a fractional value ("12.2 MP").
    public var display: String?

    public init(_ value: FieldValue) {
        switch value {
        case .text(let text): kind = .text; self.text = text
        case .number(let number): kind = .number; self.number = number
        case .decimal(let number, let display):
            kind = .decimal
            self.decimal = number
            self.display = display
        case .boolean(let flag): kind = .boolean; self.boolean = flag
        case .date(let date): kind = .date; self.date = date
        }
    }

    public var value: FieldValue? {
        switch kind {
        case .text: return text.map(FieldValue.text)
        case .number: return number.map(FieldValue.number)
        case .decimal: return decimal.map { FieldValue.decimal($0, display: display) }
        case .boolean: return boolean.map(FieldValue.boolean)
        case .date: return date.map(FieldValue.date)
        }
    }
}
