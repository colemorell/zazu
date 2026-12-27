import Contacts
import Foundation

final class Contacts {
    private static let label = "Zazu"
    private let store = CNContactStore()
    private let lock = NSLock()
    private let staleLock = NSLock()
    private var names: [String: [String]] = [:]
    private var loaded = false
    private var stale = false
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: nil) { [weak self] _ in
            self?.invalidate()
        }
    }

    deinit { observer.map(NotificationCenter.default.removeObserver) }

    static var authorized: Bool { CNContactStore.authorizationStatus(for: .contacts) == .authorized }

    static func isLabel(_ name: String) -> Bool {
        name.range(of: "^\(label) [A-Z2-9]{6}$", options: .regularExpression) != nil
    }

    func requestAccess() {
        guard CNContactStore.authorizationStatus(for: .contacts) == .notDetermined else { return }
        let asked = DispatchSemaphore(value: 0)
        store.requestAccess(for: .contacts) { _, _ in asked.signal() }
        asked.wait()
    }

    func invalidate() {
        staleLock.lock()
        stale = true
        staleLock.unlock()
    }

    func ensure(_ handle: String) {
        lock.lock()
        defer { lock.unlock() }
        guard handle.contains("@") || handle.hasPrefix("+"), load(), matches(handle).isEmpty else { return }
        let c = CNMutableContact()
        c.givenName = Self.label
        c.familyName = String((0..<6).map { _ in "ABCDEFGHJKLMNPQRSTUVWXYZ23456789".randomElement()! })
        if handle.contains("@") {
            c.emailAddresses = [CNLabeledValue(label: CNLabelOther, value: handle as NSString)]
        } else {
            c.phoneNumbers = [CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: handle))]
        }
        let save = CNSaveRequest()
        save.add(c, toContainerWithIdentifier: nil)
        do {
            try store.execute(save)
            names[Self.key(handle), default: []].append("\(c.givenName) \(c.familyName)")
            log("contact created")
        } catch {
            log("contact not saved")
        }
    }

    func uniqueName(for handle: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard load() else { return nil }
        let mine = matches(handle)
        guard mine.count == 1, let name = mine.first, !name.isEmpty else { return nil }
        return names.values.reduce(0) { $0 + $1.filter { $0 == name }.count } == 1 ? name : nil
    }

    private func load() -> Bool {
        guard Self.authorized else { return false }
        staleLock.lock()
        let fresh = loaded && !stale
        stale = false
        staleLock.unlock()
        if fresh { return true }
        let keys = [CNContactPhoneNumbersKey as CNKeyDescriptor, CNContactEmailAddressesKey as CNKeyDescriptor,
                    CNContactFormatter.descriptorForRequiredKeys(for: .fullName)]
        var index: [String: [String]] = [:]
        do {
            try store.enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { c, _ in
                let name = CNContactFormatter.string(from: c, style: .fullName) ?? ""
                let handles = c.phoneNumbers.map(\.value.stringValue) + c.emailAddresses.map { $0.value as String }
                for h in Set(handles.map(Self.key)) { index[h, default: []].append(name) }
            }
        } catch {
            log("contacts unreadable")
            invalidate()
            return false
        }
        names = index
        loaded = true
        return true
    }

    private func matches(_ handle: String) -> [String] {
        let exact = names[Self.key(handle)] ?? []
        guard handle.hasPrefix("+1"), handle.count == 12 else { return exact }
        return exact + (names[String(handle.dropFirst(2))] ?? [])
    }

    private static func key(_ handle: String) -> String {
        if handle.contains("@") { return handle.lowercased() }
        let digits = handle.filter(\.isNumber)
        if handle.hasPrefix("+") { return "+" + digits }
        return digits.count == 11 && digits.hasPrefix("1") ? "+" + digits : digits
    }
}
