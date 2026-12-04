#if MINIS_GECKO_BROWSER
import UIKit
import GeckoView

// Fixed R controls; modified only for exact replies, nesting, bounded selection.
//
//  GeckoChoiceViewController.swift
//  Reynard
//
//  Created by Minh Ton on 17/6/26.
//


final class GeckoChoiceViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private let cellReuseIdentifier = "cell"
    private var choices: [PromptChoice]
    private var selectedIds: Set<String>
    private var sections: [(title: String?, items: [PromptChoice])] = []
    private var tableView: UITableView!
    private var onDone: (([String]?) -> Void)?
    private let single: Bool
    private let disabledIDs: Set<String>
    
    override func viewDidLoad() {
        super.viewDidLoad()
        configureNavigation()
        configureTableView()
    }
    
    init(choices: [PromptChoice], single: Bool, disabledIDs: Set<String>, onDone: @escaping ([String]?) -> Void) {
        self.disabledIDs = disabledIDs
        self.single = single
        self.choices = choices
        self.onDone = onDone
        self.selectedIds = Self.collectSelectedIds(from: choices)
        super.init(nibName: nil, bundle: nil)
        rebuildSections()
    }
    
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    
    // MARK: - Updates
    
    func updateChoices(_ updatedChoices: [PromptChoice]) {
        choices = updatedChoices
        rebuildSections()
        tableView?.reloadData()
    }
    
    // MARK: - Setup
    
    private func configureNavigation() {
        title = "网页选项"
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done,
            target: self,
            action: #selector(doneTapped)
        )
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .cancel,
            target: self,
            action: #selector(cancelTapped)
        )
    }
    
    private func configureTableView() {
        tableView = UITableView(frame: view.bounds, style: .insetGrouped)
        tableView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        tableView.dataSource = self
        tableView.delegate = self
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: cellReuseIdentifier)
        view.addSubview(tableView)
    }
    
    // MARK: - Sections
    
    private func rebuildSections() {
        sections = []
        
        func append(_ entries: [PromptChoice], title: String? = nil) {
            var leaves: [PromptChoice] = []
            func flush() {
                if !leaves.isEmpty { sections.append((title: title, items: leaves)); leaves.removeAll() }
            }
            for item in entries {
                if item.separator { flush() }
                else if let sub = item.items { flush(); append(sub, title: String(item.label.prefix(128))) }
                else { leaves.append(item) }
            }
            flush()
        }
        append(choices)
    }

    private static func collectSelectedIds(from choices: [PromptChoice]) -> Set<String> {
        var ids = Set<String>()
        for choice in choices {
            if choice.items == nil && !choice.separator && choice.selected {
                ids.insert(choice.id)
            }
            if let items = choice.items {
                ids.formUnion(collectSelectedIds(from: items))
            }
        }
        return ids
    }
    
    // MARK: - Actions
    
    @objc private func doneTapped() {
        let result = selectedIds.sorted()
        let done = onDone; onDone = nil; done?(result)
    }
    
    @objc private func cancelTapped() {
        let done = onDone; onDone = nil; done?(nil)
    }
    
    // MARK: - UITableViewDataSource
    
    func numberOfSections(in tableView: UITableView) -> Int {
        sections.count
    }
    
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        sections[section].items.count
    }
    
    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        sections[section].title
    }
    
    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: cellReuseIdentifier, for: indexPath)
        let item = sections[indexPath.section].items[indexPath.row]
        cell.textLabel?.text = String(item.label.prefix(512))
        cell.accessoryType = selectedIds.contains(item.id) ? .checkmark : .none
        cell.textLabel?.isEnabled = !disabledIDs.contains(item.id)
        cell.selectionStyle = disabledIDs.contains(item.id) ? .none : .default
        return cell
    }
    
    // MARK: - UITableViewDelegate
    
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let item = sections[indexPath.section].items[indexPath.row]
        guard !disabledIDs.contains(item.id) else { return }
        
        if single {
            let done = onDone; onDone = nil; done?([item.id]); return
        }
        if selectedIds.contains(item.id) {
            selectedIds.remove(item.id)
        } else {
            selectedIds.insert(item.id)
        }
        tableView.reloadRows(at: [indexPath], with: .automatic)
    }
}

//
//  GeckoDateViewController.swift
//  Reynard
//
//  Created by Minh Ton on 17/6/26.
//


final class GeckoDateViewController: UIViewController {
    private enum UX {
        static let contentSize = CGSize(width: 320, height: 216)
    }
    
    private let datePicker = UIDatePicker()
    private let date: Date
    private let pickerMode: UIDatePicker.Mode
    private let minDate: Date?
    private let maxDate: Date?
    private let minuteInterval: Int
    private let timeZone: TimeZone
    
    var selectedDate: Date {
        datePicker.date
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        configureView()
        configureDatePicker()
        installDatePicker()
    }
    
    init(date: Date, pickerMode: UIDatePicker.Mode, minDate: Date?, maxDate: Date?, minuteInterval: Int, timeZone: TimeZone) {
        self.timeZone = timeZone
        self.date = date
        self.pickerMode = pickerMode
        self.minDate = minDate
        self.maxDate = maxDate
        self.minuteInterval = minuteInterval
        super.init(nibName: nil, bundle: nil)
    }
    
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    
    private func configureView() {
        view.backgroundColor = .systemBackground
        preferredContentSize = UX.contentSize
    }
    
    private func configureDatePicker() {
        datePicker.calendar = Calendar(identifier: .gregorian)
        datePicker.timeZone = timeZone
        datePicker.datePickerMode = pickerMode
        if #available(iOS 13.4, *) {
            datePicker.preferredDatePickerStyle = .wheels
        }
        datePicker.date = date
        datePicker.minimumDate = minDate
        datePicker.maximumDate = maxDate
        if minuteInterval > 1 {
            datePicker.minuteInterval = minuteInterval
        }
    }
    
    private func installDatePicker() {
        datePicker.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(datePicker)
        NSLayoutConstraint.activate([
            datePicker.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            datePicker.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            datePicker.topAnchor.constraint(equalTo: view.topAnchor),
            datePicker.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }
}

@MainActor
extension GeckoDateConfiguration {
    var pickerMode: UIDatePicker.Mode {
        switch mode {
        case .date: return .date
        case .time: return .time
        case .dateAndTime: return .dateAndTime
        }
    }
}
#endif
