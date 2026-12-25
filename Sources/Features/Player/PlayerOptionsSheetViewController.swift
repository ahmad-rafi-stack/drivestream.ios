import UIKit

/// VLC-inspired translucent dark options sheet with 4 focused sub-panels:
/// Video Filters (5 real-time libmpv sliders), Subtitle Style, Sleep Timer, and Chapters.
final class PlayerOptionsSheetViewController: UIViewController {
    enum Page {
        case mainMenu
        case videoFilters
        case subtitleStyle
        case sleepTimer
        case chapters
    }

    private static let amberColor = UIColor(red: 245.0 / 255.0, green: 158.0 / 255.0, blue: 11.0 / 255.0, alpha: 1.0)
    private static let panelBackground = UIColor(red: 22.0 / 255.0, green: 22.0 / 255.0, blue: 25.0 / 255.0, alpha: 0.96)

    private static let subtitleColorPresets: [(hex: String, name: String, color: UIColor)] = [
        ("#FFFFFFFF", "Putih", .white),
        ("#FFFACC15", "Kuning", UIColor(red: 250.0 / 255.0, green: 204.0 / 255.0, blue: 21.0 / 255.0, alpha: 1.0)),
        ("#FF38BDF8", "Cyan", UIColor(red: 56.0 / 255.0, green: 189.0 / 255.0, blue: 248.0 / 255.0, alpha: 1.0)),
        ("#FF4ADE80", "Hijau", UIColor(red: 74.0 / 255.0, green: 222.0 / 255.0, blue: 128.0 / 255.0, alpha: 1.0)),
        ("#FFF59E0B", "Oranye", UIColor(red: 245.0 / 255.0, green: 158.0 / 255.0, blue: 11.0 / 255.0, alpha: 1.0)),
        ("#FFF472B6", "Pink", UIColor(red: 244.0 / 255.0, green: 114.0 / 255.0, blue: 182.0 / 255.0, alpha: 1.0))
    ]

    private static let subtitleFontPresets: [(label: String, fontName: String)] = [
        ("Default", ""),
        ("Helvetica Neue", "Helvetica Neue"),
        ("Avenir Next", "Avenir Next"),
        ("Arial", "Arial"),
        ("Georgia", "Georgia"),
        ("Trebuchet MS", "Trebuchet MS"),
        ("Courier New", "Courier New")
    ]

    var onFiltersChanged: ((VideoFilterSettings) -> Void)?
    var onSubtitleStyleChanged: ((SubtitleStyleSettings) -> Void)?
    var onSetSleepTimer: ((TimeInterval) -> Void)?
    var onCancelSleepTimer: (() -> Void)?
    var onSelectChapter: ((MediaChapter) -> Void)?
    var onDismissed: (() -> Void)?

    private var currentPage: Page
    private var filters: VideoFilterSettings
    private var subtitleStyle: SubtitleStyleSettings
    private let chapters: [MediaChapter]
    private let currentChapterIndex: Int
    private let sleepTimerRemainingProvider: () -> TimeInterval?

    private let backdropView = UIView()
    private let panelView = UIView()
    private let headerBackButton = UIButton(type: .system)
    private let headerTitleLabel = UILabel()
    private var headerTitleLeadingConstraint: NSLayoutConstraint!
    private let headerResetButton = UIButton(type: .system)
    private let headerCloseButton = UIButton(type: .system)
    private let contentContainer = UIView()

    private var filterSliders: [(label: UILabel, slider: UISlider, valueLabel: UILabel, key: WritableKeyPath<VideoFilterSettings, Int>)] = []
    private var subtitlePreviewBox: UIView?
    private var subtitlePreviewLabel: UILabel?
    private var subtitleColorButtons: [(hex: String, button: UIButton)] = []
    private var subtitleFontButtons: [(fontName: String, button: UIButton)] = []
    private var subtitleEdgeButtons: [(style: SubtitleEdgeStyle, button: UIButton)] = []
    private var subtitleScaleSlider: UISlider?
    private var subtitleScaleValueLabel: UILabel?
    private var subtitlePosSlider: UISlider?
    private var subtitlePosValueLabel: UILabel?
    private var subtitleBoldSwitch: UISwitch?
    private var subtitleBoxSwitch: UISwitch?
    private var subtitleOverrideASSSwitch: UISwitch?
    private var sleepPicker: UIPickerView?
    private var sleepSetButton: UIButton?
    private var sleepStatusLabel: UILabel?
    private var sleepCancelButton: UIButton?
    private var selectedHours: Int = 0
    private var selectedMinutes: Int = 30
    private var chaptersTableView: UITableView?
    private var mainMenuBadges: (filter: UILabel, subtitle: UILabel, sleep: UILabel, chapter: UILabel)?

    init(
        initialPage: Page = .mainMenu,
        filters: VideoFilterSettings,
        subtitleStyle: SubtitleStyleSettings,
        chapters: [MediaChapter],
        currentChapterIndex: Int,
        sleepTimerRemainingProvider: @escaping () -> TimeInterval?
    ) {
        self.currentPage = initialPage
        self.filters = filters
        self.subtitleStyle = subtitleStyle
        self.chapters = chapters
        self.currentChapterIndex = currentChapterIndex
        self.sleepTimerRemainingProvider = sleepTimerRemainingProvider
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overCurrentContext
        modalTransitionStyle = .crossDissolve
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        return OrientationLockManager.shared.supportedInterfaceOrientations
    }

    override var prefersStatusBarHidden: Bool {
        return true
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        setupBackdrop()
        setupPanel()
        renderPage(currentPage, animated: false)
    }

    private func setupBackdrop() {
        backdropView.translatesAutoresizingMaskIntoConstraints = false
        backdropView.backgroundColor = UIColor.black.withAlphaComponent(0.32)
        view.addSubview(backdropView)

        let dismissTap = UITapGestureRecognizer(target: self, action: #selector(handleBackdropTapped))
        dismissTap.delegate = self
        view.addGestureRecognizer(dismissTap)

        NSLayoutConstraint.activate([
            backdropView.topAnchor.constraint(equalTo: view.topAnchor),
            backdropView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            backdropView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdropView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
    }

    private func setupPanel() {
        panelView.translatesAutoresizingMaskIntoConstraints = false
        panelView.backgroundColor = Self.panelBackground
        panelView.layer.cornerRadius = 18
        panelView.layer.borderWidth = 0.6
        panelView.layer.borderColor = UIColor.white.withAlphaComponent(0.14).cgColor
        panelView.clipsToBounds = true
        view.addSubview(panelView)

        let backCfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        headerBackButton.translatesAutoresizingMaskIntoConstraints = false
        headerBackButton.setImage(UIImage(systemName: "chevron.left", withConfiguration: backCfg), for: .normal)
        headerBackButton.tintColor = .white
        headerBackButton.addTarget(self, action: #selector(handleHeaderBackTapped), for: .touchUpInside)

        headerTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        headerTitleLabel.textColor = .white
        headerTitleLabel.font = .systemFont(ofSize: 16, weight: .bold)

        headerResetButton.translatesAutoresizingMaskIntoConstraints = false
        headerResetButton.setTitle("Reset", for: .normal)
        headerResetButton.setTitleColor(Self.amberColor, for: .normal)
        headerResetButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        headerResetButton.addTarget(self, action: #selector(handleHeaderResetTapped), for: .touchUpInside)

        let closeCfg = UIImage.SymbolConfiguration(pointSize: 14, weight: .bold)
        headerCloseButton.translatesAutoresizingMaskIntoConstraints = false
        headerCloseButton.setImage(UIImage(systemName: "xmark", withConfiguration: closeCfg), for: .normal)
        headerCloseButton.tintColor = UIColor.white.withAlphaComponent(0.75)
        headerCloseButton.addTarget(self, action: #selector(handleCloseButtonTapped), for: .touchUpInside)

        let separator = UIView()
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.backgroundColor = UIColor.white.withAlphaComponent(0.10)

        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        panelView.addSubview(headerBackButton)
        panelView.addSubview(headerTitleLabel)
        panelView.addSubview(headerResetButton)
        panelView.addSubview(headerCloseButton)
        panelView.addSubview(separator)
        panelView.addSubview(contentContainer)

        let preferredWidth = panelView.widthAnchor.constraint(equalToConstant: 420)
        preferredWidth.priority = .defaultHigh
        headerTitleLeadingConstraint = headerTitleLabel.leadingAnchor.constraint(equalTo: panelView.leadingAnchor, constant: 18)

        NSLayoutConstraint.activate([
            panelView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            panelView.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            panelView.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            panelView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10),
            panelView.heightAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.heightAnchor, multiplier: 0.78),
            preferredWidth,

            headerBackButton.leadingAnchor.constraint(equalTo: panelView.leadingAnchor, constant: 10),
            headerBackButton.topAnchor.constraint(equalTo: panelView.topAnchor, constant: 10),
            headerBackButton.widthAnchor.constraint(equalToConstant: 34),
            headerBackButton.heightAnchor.constraint(equalToConstant: 34),

            headerTitleLabel.centerYAnchor.constraint(equalTo: headerBackButton.centerYAnchor),
            headerTitleLeadingConstraint,

            headerCloseButton.trailingAnchor.constraint(equalTo: panelView.trailingAnchor, constant: -10),
            headerCloseButton.centerYAnchor.constraint(equalTo: headerBackButton.centerYAnchor),
            headerCloseButton.widthAnchor.constraint(equalToConstant: 34),
            headerCloseButton.heightAnchor.constraint(equalToConstant: 34),

            headerResetButton.trailingAnchor.constraint(equalTo: headerCloseButton.leadingAnchor, constant: -6),
            headerResetButton.centerYAnchor.constraint(equalTo: headerBackButton.centerYAnchor),

            separator.topAnchor.constraint(equalTo: headerBackButton.bottomAnchor, constant: 8),
            separator.leadingAnchor.constraint(equalTo: panelView.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: panelView.trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: 0.5),

            contentContainer.topAnchor.constraint(equalTo: separator.bottomAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: panelView.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: panelView.trailingAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: panelView.bottomAnchor)
        ])
    }

    private func renderPage(_ page: Page, animated: Bool) {
        currentPage = page
        contentContainer.subviews.forEach { $0.removeFromSuperview() }
        filterSliders.removeAll()
        subtitlePreviewBox = nil
        subtitlePreviewLabel = nil
        subtitleColorButtons.removeAll()
        subtitleFontButtons.removeAll()
        subtitleEdgeButtons.removeAll()
        subtitleScaleSlider = nil
        subtitleScaleValueLabel = nil
        subtitlePosSlider = nil
        subtitlePosValueLabel = nil
        subtitleBoldSwitch = nil
        subtitleBoxSwitch = nil
        subtitleOverrideASSSwitch = nil
        sleepPicker = nil
        sleepSetButton = nil
        sleepStatusLabel = nil
        sleepCancelButton = nil
        chaptersTableView = nil
        mainMenuBadges = nil

        let isSubPage = (page != .mainMenu)
        let usesLightBackdrop = (page == .videoFilters || page == .subtitleStyle)
        headerBackButton.isHidden = !isSubPage
        headerResetButton.isHidden = !usesLightBackdrop
        headerTitleLeadingConstraint.constant = isSubPage ? 44 : 18

        UIView.animate(withDuration: animated ? 0.18 : 0.0) {
            self.backdropView.backgroundColor = UIColor.black.withAlphaComponent(usesLightBackdrop ? 0.08 : 0.32)
        }

        switch page {
        case .mainMenu:
            headerTitleLabel.text = "Opsi Pemutar"
            buildMainMenu()
        case .videoFilters:
            headerTitleLabel.text = "Filter Video"
            buildVideoFiltersPage()
        case .subtitleStyle:
            headerTitleLabel.text = "Gaya Subtitle"
            buildSubtitleStylePage()
        case .sleepTimer:
            headerTitleLabel.text = "Pengatur Waktu Tidur"
            buildSleepTimerPage()
        case .chapters:
            headerTitleLabel.text = "Pilih Babak"
            buildChaptersPage()
        }
    }

    // MARK: - 1. Main Menu (4 Focused Items)

    private func buildMainMenu() {
        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.spacing = 4
        contentContainer.addSubview(stack)

        let (filterRow, filterBadge) = makeMenuRow(
            icon: "slider.horizontal.3",
            title: "Filter Video",
            action: #selector(handleOpenFilters)
        )
        let (subtitleRow, subtitleBadge) = makeMenuRow(
            icon: "textformat",
            title: "Gaya Subtitle",
            action: #selector(handleOpenSubtitleStyle)
        )
        let (sleepRow, sleepBadge) = makeMenuRow(
            icon: "moon.zzz.fill",
            title: "Pengatur Waktu Tidur",
            action: #selector(handleOpenSleepTimer)
        )
        let (chapterRow, chapterBadge) = makeMenuRow(
            icon: "list.bullet",
            title: "Pilih Babak",
            action: #selector(handleOpenChapters)
        )

        mainMenuBadges = (filterBadge, subtitleBadge, sleepBadge, chapterBadge)
        refreshMainMenuBadges()

        stack.addArrangedSubview(filterRow)
        stack.addArrangedSubview(subtitleRow)
        stack.addArrangedSubview(sleepRow)
        stack.addArrangedSubview(chapterRow)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentContainer.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor, constant: -12)
        ])
    }

    private func refreshMainMenuBadges() {
        guard let badges = mainMenuBadges else { return }
        if filters.isActive {
            badges.filter.text = "Aktif"
            badges.filter.textColor = Self.amberColor
        } else {
            badges.filter.text = ""
        }

        if subtitleStyle.isCustom {
            badges.subtitle.text = "Kustom"
            badges.subtitle.textColor = Self.amberColor
        } else {
            badges.subtitle.text = "Bawaan"
            badges.subtitle.textColor = UIColor.white.withAlphaComponent(0.55)
        }

        if let remaining = sleepTimerRemainingProvider(), remaining > 0 {
            badges.sleep.text = formatSleepRemaining(remaining)
            badges.sleep.textColor = Self.amberColor
        } else {
            badges.sleep.text = "Mati"
            badges.sleep.textColor = UIColor.white.withAlphaComponent(0.55)
        }

        if chapters.isEmpty {
            badges.chapter.text = "Tidak ada"
            badges.chapter.textColor = UIColor.white.withAlphaComponent(0.55)
        } else {
            badges.chapter.text = "\(chapters.count) babak"
            badges.chapter.textColor = UIColor.white.withAlphaComponent(0.75)
        }
    }

    private func makeMenuRow(icon: String, title: String, action: Selector) -> (UIControl, UILabel) {
        let row = UIControl()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.backgroundColor = UIColor.white.withAlphaComponent(0.06)
        row.layer.cornerRadius = 12
        row.addTarget(self, action: action, for: .touchUpInside)

        let iconCfg = UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
        let iconView = UIImageView(image: UIImage(systemName: icon, withConfiguration: iconCfg))
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.tintColor = .white
        iconView.contentMode = .scaleAspectFit
        iconView.isUserInteractionEnabled = false

        let titleLbl = UILabel()
        titleLbl.translatesAutoresizingMaskIntoConstraints = false
        titleLbl.text = title
        titleLbl.textColor = .white
        titleLbl.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLbl.isUserInteractionEnabled = false

        let badgeLbl = UILabel()
        badgeLbl.translatesAutoresizingMaskIntoConstraints = false
        badgeLbl.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        badgeLbl.textAlignment = .right
        badgeLbl.isUserInteractionEnabled = false

        let chevron = UIImageView(
            image: UIImage(
                systemName: "chevron.right",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            )
        )
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.tintColor = UIColor.white.withAlphaComponent(0.45)
        chevron.isUserInteractionEnabled = false

        row.addSubview(iconView)
        row.addSubview(titleLbl)
        row.addSubview(badgeLbl)
        row.addSubview(chevron)

        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 50),

            iconView.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 14),
            iconView.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 22),
            iconView.heightAnchor.constraint(equalToConstant: 22),

            titleLbl.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 12),
            titleLbl.centerYAnchor.constraint(equalTo: row.centerYAnchor),

            chevron.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -14),
            chevron.centerYAnchor.constraint(equalTo: row.centerYAnchor),

            badgeLbl.trailingAnchor.constraint(equalTo: chevron.leadingAnchor, constant: -8),
            badgeLbl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            badgeLbl.leadingAnchor.constraint(greaterThanOrEqualTo: titleLbl.trailingAnchor, constant: 8)
        ])

        return (row, badgeLbl)
    }

    // MARK: - 2. Video Filters Sub-Panel (Real-time mpv Shaders)

    private func buildVideoFiltersPage() {
        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.showsVerticalScrollIndicator = true
        contentContainer.addSubview(scroll)

        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.spacing = 12
        scroll.addSubview(stack)

        let specs: [(String, WritableKeyPath<VideoFilterSettings, Int>)] = [
            ("Kecerahan", \.brightness),
            ("Kontras", \.contrast),
            ("Rona", \.hue),
            ("Saturasi", \.saturation),
            ("Gamma", \.gamma)
        ]

        for (idx, spec) in specs.enumerated() {
            let row = UIView()
            let titleLbl = UILabel()
            titleLbl.text = spec.0
            titleLbl.textColor = .white
            titleLbl.font = .systemFont(ofSize: 13.5, weight: .semibold)

            let valueLbl = UILabel()
            let initialVal = filters[keyPath: spec.1]
            valueLbl.text = formatFilterValue(initialVal)
            valueLbl.textColor = initialVal == 0 ? UIColor.white.withAlphaComponent(0.65) : Self.amberColor
            valueLbl.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .bold)
            valueLbl.textAlignment = .right

            let topRow = UIStackView(arrangedSubviews: [titleLbl, valueLbl])
            topRow.translatesAutoresizingMaskIntoConstraints = false
            topRow.axis = .horizontal
            topRow.alignment = .center

            let slider = UISlider()
            slider.translatesAutoresizingMaskIntoConstraints = false
            slider.minimumValue = -100
            slider.maximumValue = 100
            slider.value = Float(initialVal)
            slider.minimumTrackTintColor = Self.amberColor
            slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.24)
            slider.thumbTintColor = Self.amberColor
            slider.tag = idx
            slider.addTarget(self, action: #selector(handleFilterSliderChanged(_:)), for: .valueChanged)

            row.addSubview(topRow)
            row.addSubview(slider)

            NSLayoutConstraint.activate([
                topRow.topAnchor.constraint(equalTo: row.topAnchor),
                topRow.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                topRow.trailingAnchor.constraint(equalTo: row.trailingAnchor),

                slider.topAnchor.constraint(equalTo: topRow.bottomAnchor, constant: 4),
                slider.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                slider.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                slider.bottomAnchor.constraint(equalTo: row.bottomAnchor)
            ])

            filterSliders.append((titleLbl, slider, valueLbl, spec.1))
            stack.addArrangedSubview(row)
        }

        let scrollHeight = scroll.heightAnchor.constraint(equalTo: stack.heightAnchor, constant: 26)
        scrollHeight.priority = .defaultLow

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            scrollHeight,

            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -14),
            stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -16)
        ])
    }

    // MARK: - 3. Subtitle Style Sub-Panel (Real-time libmpv Subtitle Styling)

    private func buildSubtitleStylePage() {
        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.showsVerticalScrollIndicator = true
        contentContainer.addSubview(scroll)

        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.spacing = 14
        scroll.addSubview(stack)

        // Live preview banner (updates font, color, edge style, scale, bold, and box immediately)
        let previewContainer = UIView()
        previewContainer.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.backgroundColor = UIColor(white: 0.24, alpha: 0.85)
        previewContainer.layer.cornerRadius = 12
        previewContainer.layer.borderWidth = 0.6
        previewContainer.layer.borderColor = UIColor.white.withAlphaComponent(0.14).cgColor
        previewContainer.clipsToBounds = true
        previewContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 58).isActive = true

        let previewBox = UIView()
        previewBox.translatesAutoresizingMaskIntoConstraints = false
        previewBox.layer.cornerRadius = 6
        previewBox.clipsToBounds = true
        previewContainer.addSubview(previewBox)
        subtitlePreviewBox = previewBox

        let previewLbl = UILabel()
        previewLbl.translatesAutoresizingMaskIntoConstraints = false
        previewLbl.textAlignment = .center
        previewLbl.numberOfLines = 2
        previewBox.addSubview(previewLbl)
        subtitlePreviewLabel = previewLbl

        NSLayoutConstraint.activate([
            previewBox.centerXAnchor.constraint(equalTo: previewContainer.centerXAnchor),
            previewBox.centerYAnchor.constraint(equalTo: previewContainer.centerYAnchor),
            previewBox.topAnchor.constraint(greaterThanOrEqualTo: previewContainer.topAnchor, constant: 8),
            previewBox.bottomAnchor.constraint(lessThanOrEqualTo: previewContainer.bottomAnchor, constant: -8),
            previewBox.leadingAnchor.constraint(greaterThanOrEqualTo: previewContainer.leadingAnchor, constant: 12),
            previewBox.trailingAnchor.constraint(lessThanOrEqualTo: previewContainer.trailingAnchor, constant: -12),

            previewLbl.topAnchor.constraint(equalTo: previewBox.topAnchor, constant: 4),
            previewLbl.bottomAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: -4),
            previewLbl.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor, constant: 10),
            previewLbl.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -10)
        ])
        stack.addArrangedSubview(previewContainer)

        // Color swatches row
        let colorTitle = makeSectionTitle("Warna Teks")
        let colorRow = UIStackView()
        colorRow.axis = .horizontal
        colorRow.spacing = 12
        colorRow.alignment = .center
        colorRow.distribution = .fill

        let checkCfg = UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)
        for (idx, preset) in Self.subtitleColorPresets.enumerated() {
            let btn = UIButton(type: .custom)
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.backgroundColor = preset.color
            btn.layer.cornerRadius = 16
            btn.tintColor = .black
            btn.setImage(UIImage(systemName: "checkmark", withConfiguration: checkCfg), for: .selected)
            btn.setImage(nil, for: .normal)
            btn.tag = idx
            btn.accessibilityLabel = preset.name
            btn.addTarget(self, action: #selector(handleSubtitleColorTapped(_:)), for: .touchUpInside)
            btn.widthAnchor.constraint(equalToConstant: 32).isActive = true
            btn.heightAnchor.constraint(equalToConstant: 32).isActive = true
            subtitleColorButtons.append((preset.hex, btn))
            colorRow.addArrangedSubview(btn)
        }
        colorRow.addArrangedSubview(UIView())

        let colorSection = UIStackView(arrangedSubviews: [colorTitle, colorRow])
        colorSection.axis = .vertical
        colorSection.spacing = 8
        stack.addArrangedSubview(colorSection)

        // Font chips horizontal scroll row
        let fontTitle = makeSectionTitle("Jenis Font")
        let fontScroll = UIScrollView()
        fontScroll.translatesAutoresizingMaskIntoConstraints = false
        fontScroll.showsHorizontalScrollIndicator = false
        let fontStack = UIStackView()
        fontStack.translatesAutoresizingMaskIntoConstraints = false
        fontStack.axis = .horizontal
        fontStack.spacing = 8
        fontScroll.addSubview(fontStack)

        for (idx, preset) in Self.subtitleFontPresets.enumerated() {
            let chip = UIButton(type: .system)
            chip.setTitle(preset.label, for: .normal)
            let previewFont = preset.fontName.isEmpty
                ? UIFont.systemFont(ofSize: 13, weight: .medium)
                : (UIFont(name: preset.fontName, size: 13) ?? .systemFont(ofSize: 13, weight: .medium))
            chip.titleLabel?.font = previewFont
            chip.contentEdgeInsets = UIEdgeInsets(top: 7, left: 12, bottom: 7, right: 12)
            chip.layer.cornerRadius = 10
            chip.layer.borderWidth = 1.2
            chip.tag = idx
            chip.addTarget(self, action: #selector(handleSubtitleFontTapped(_:)), for: .touchUpInside)
            subtitleFontButtons.append((preset.fontName, chip))
            fontStack.addArrangedSubview(chip)
        }

        NSLayoutConstraint.activate([
            fontStack.topAnchor.constraint(equalTo: fontScroll.contentLayoutGuide.topAnchor),
            fontStack.bottomAnchor.constraint(equalTo: fontScroll.contentLayoutGuide.bottomAnchor),
            fontStack.leadingAnchor.constraint(equalTo: fontScroll.contentLayoutGuide.leadingAnchor),
            fontStack.trailingAnchor.constraint(equalTo: fontScroll.contentLayoutGuide.trailingAnchor),
            fontScroll.heightAnchor.constraint(equalTo: fontStack.heightAnchor)
        ])

        let fontSection = UIStackView(arrangedSubviews: [fontTitle, fontScroll])
        fontSection.axis = .vertical
        fontSection.spacing = 8
        stack.addArrangedSubview(fontSection)

        // Edge style presets row
        let edgeTitle = makeSectionTitle("Gaya Tepi")
        let edgeScroll = UIScrollView()
        edgeScroll.translatesAutoresizingMaskIntoConstraints = false
        edgeScroll.showsHorizontalScrollIndicator = false
        let edgeStack = UIStackView()
        edgeStack.translatesAutoresizingMaskIntoConstraints = false
        edgeStack.axis = .horizontal
        edgeStack.spacing = 8
        edgeScroll.addSubview(edgeStack)

        for (idx, style) in SubtitleEdgeStyle.allCases.enumerated() {
            let chip = UIButton(type: .system)
            chip.setTitle(style.label, for: .normal)
            chip.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .semibold)
            chip.contentEdgeInsets = UIEdgeInsets(top: 7, left: 12, bottom: 7, right: 12)
            chip.layer.cornerRadius = 10
            chip.layer.borderWidth = 1.2
            chip.tag = idx
            chip.addTarget(self, action: #selector(handleSubtitleEdgeTapped(_:)), for: .touchUpInside)
            subtitleEdgeButtons.append((style, chip))
            edgeStack.addArrangedSubview(chip)
        }

        NSLayoutConstraint.activate([
            edgeStack.topAnchor.constraint(equalTo: edgeScroll.contentLayoutGuide.topAnchor),
            edgeStack.bottomAnchor.constraint(equalTo: edgeScroll.contentLayoutGuide.bottomAnchor),
            edgeStack.leadingAnchor.constraint(equalTo: edgeScroll.contentLayoutGuide.leadingAnchor),
            edgeStack.trailingAnchor.constraint(equalTo: edgeScroll.contentLayoutGuide.trailingAnchor),
            edgeScroll.heightAnchor.constraint(equalTo: edgeStack.heightAnchor)
        ])

        let edgeSection = UIStackView(arrangedSubviews: [edgeTitle, edgeScroll])
        edgeSection.axis = .vertical
        edgeSection.spacing = 8
        stack.addArrangedSubview(edgeSection)

        // Size slider (60% - 180%)
        let scaleTitle = makeSectionTitle("Ukuran Teks")
        let scaleValueLbl = UILabel()
        scaleValueLbl.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .bold)
        scaleValueLbl.textAlignment = .right
        subtitleScaleValueLabel = scaleValueLbl

        let scaleHeader = UIStackView(arrangedSubviews: [scaleTitle, scaleValueLbl])
        scaleHeader.axis = .horizontal
        scaleHeader.alignment = .center

        let scaleSlider = UISlider()
        scaleSlider.minimumValue = 0.60
        scaleSlider.maximumValue = 1.80
        scaleSlider.minimumTrackTintColor = Self.amberColor
        scaleSlider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.24)
        scaleSlider.thumbTintColor = Self.amberColor
        scaleSlider.addTarget(self, action: #selector(handleSubtitleScaleChanged(_:)), for: .valueChanged)
        subtitleScaleSlider = scaleSlider

        let scaleSection = UIStackView(arrangedSubviews: [scaleHeader, scaleSlider])
        scaleSection.axis = .vertical
        scaleSection.spacing = 4
        stack.addArrangedSubview(scaleSection)

        // Vertical position slider (raises subtitle 0% - 20% from bottom edge)
        let posTitle = makeSectionTitle("Posisi dari Bawah")
        let posValueLbl = UILabel()
        posValueLbl.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .bold)
        posValueLbl.textAlignment = .right
        subtitlePosValueLabel = posValueLbl

        let posHeader = UIStackView(arrangedSubviews: [posTitle, posValueLbl])
        posHeader.axis = .horizontal
        posHeader.alignment = .center

        let posSlider = UISlider()
        posSlider.minimumValue = 0
        posSlider.maximumValue = 20
        posSlider.minimumTrackTintColor = Self.amberColor
        posSlider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.24)
        posSlider.thumbTintColor = Self.amberColor
        posSlider.addTarget(self, action: #selector(handleSubtitlePosChanged(_:)), for: .valueChanged)
        subtitlePosSlider = posSlider

        let posSection = UIStackView(arrangedSubviews: [posHeader, posSlider])
        posSection.axis = .vertical
        posSection.spacing = 4
        stack.addArrangedSubview(posSection)

        // Toggles
        let (boldRow, boldToggle) = makeSwitchRow(
            title: "Tebal (Bold)",
            subtitle: nil,
            action: #selector(handleSubtitleBoldChanged(_:))
        )
        subtitleBoldSwitch = boldToggle
        stack.addArrangedSubview(boldRow)

        let (boxRow, boxToggle) = makeSwitchRow(
            title: "Latar Kotak Gelap",
            subtitle: nil,
            action: #selector(handleSubtitleBoxChanged(_:))
        )
        subtitleBoxSwitch = boxToggle
        stack.addArrangedSubview(boxRow)

        let (assRow, assToggle) = makeSwitchRow(
            title: "Timpa Gaya .ass (Anime MKV)",
            subtitle: "Aktifkan agar font & warna juga menimpa subtitle .ass",
            action: #selector(handleSubtitleOverrideASSChanged(_:))
        )
        subtitleOverrideASSSwitch = assToggle
        stack.addArrangedSubview(assRow)

        let scrollHeight = scroll.heightAnchor.constraint(equalTo: stack.heightAnchor, constant: 26)
        scrollHeight.priority = .defaultLow

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            scrollHeight,

            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -14),
            stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -16)
        ])

        refreshSubtitleStyleUI(animated: false)
    }

    private func makeSectionTitle(_ text: String) -> UILabel {
        let lbl = UILabel()
        lbl.text = text
        lbl.textColor = .white
        lbl.font = .systemFont(ofSize: 13.5, weight: .semibold)
        return lbl
    }

    private func makeSwitchRow(title: String, subtitle: String?, action: Selector) -> (UIView, UISwitch) {
        let titleLbl = UILabel()
        titleLbl.text = title
        titleLbl.textColor = .white
        titleLbl.font = .systemFont(ofSize: 13.5, weight: .semibold)

        let textStack = UIStackView(arrangedSubviews: [titleLbl])
        textStack.axis = .vertical
        textStack.spacing = 2
        if let subtitle = subtitle {
            let subLbl = UILabel()
            subLbl.text = subtitle
            subLbl.textColor = UIColor.white.withAlphaComponent(0.55)
            subLbl.font = .systemFont(ofSize: 11, weight: .regular)
            subLbl.numberOfLines = 2
            textStack.addArrangedSubview(subLbl)
        }

        let toggle = UISwitch()
        toggle.onTintColor = Self.amberColor
        toggle.addTarget(self, action: action, for: .valueChanged)
        toggle.setContentHuggingPriority(.required, for: .horizontal)

        let row = UIStackView(arrangedSubviews: [textStack, toggle])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 12
        return (row, toggle)
    }

    private func refreshSubtitleStyleUI(animated: Bool) {
        let activeHex = subtitleStyle.colorHex.uppercased()
        for item in subtitleColorButtons {
            let selected = (item.hex.uppercased() == activeHex)
            item.button.isSelected = selected
            if selected {
                item.button.layer.borderWidth = 2.5
                item.button.layer.borderColor = (item.hex.uppercased() == "#FFFFFFFF")
                    ? Self.amberColor.cgColor
                    : UIColor.white.cgColor
            } else {
                item.button.layer.borderWidth = 1.0
                item.button.layer.borderColor = UIColor.white.withAlphaComponent(0.28).cgColor
            }
        }

        for item in subtitleFontButtons {
            let selected = (item.fontName == subtitleStyle.fontName)
            if selected {
                item.button.backgroundColor = Self.amberColor.withAlphaComponent(0.20)
                item.button.layer.borderColor = Self.amberColor.cgColor
                item.button.setTitleColor(Self.amberColor, for: .normal)
            } else {
                item.button.backgroundColor = UIColor.white.withAlphaComponent(0.08)
                item.button.layer.borderColor = UIColor.clear.cgColor
                item.button.setTitleColor(.white, for: .normal)
            }
        }

        for item in subtitleEdgeButtons {
            let selected = (item.style == subtitleStyle.edgeStyle)
            if selected {
                item.button.backgroundColor = Self.amberColor.withAlphaComponent(0.20)
                item.button.layer.borderColor = Self.amberColor.cgColor
                item.button.setTitleColor(Self.amberColor, for: .normal)
            } else {
                item.button.backgroundColor = UIColor.white.withAlphaComponent(0.08)
                item.button.layer.borderColor = UIColor.clear.cgColor
                item.button.setTitleColor(.white, for: .normal)
            }
        }

        let pct = Int((subtitleStyle.scale * 100.0).rounded())
        subtitleScaleSlider?.setValue(Float(subtitleStyle.scale), animated: animated)
        subtitleScaleValueLabel?.text = "\(pct)%"
        subtitleScaleValueLabel?.textColor = abs(subtitleStyle.scale - 1.0) < 0.01
            ? UIColor.white.withAlphaComponent(0.65)
            : Self.amberColor

        let offset = max(0, min(20, subtitleStyle.bottomOffset))
        subtitlePosSlider?.setValue(Float(offset), animated: animated)
        subtitlePosValueLabel?.text = offset == 0 ? "Bawah" : "+\(offset)%"
        subtitlePosValueLabel?.textColor = offset == 0
            ? UIColor.white.withAlphaComponent(0.65)
            : Self.amberColor

        subtitleBoldSwitch?.setOn(subtitleStyle.isBold, animated: animated)
        subtitleBoxSwitch?.setOn(subtitleStyle.hasBackgroundBox, animated: animated)
        subtitleOverrideASSSwitch?.setOn(subtitleStyle.overrideASSStyles, animated: animated)

        updateSubtitlePreview()
    }

    private func makePreviewFont(fontName: String, size: CGFloat, isBold: Bool) -> UIFont {
        if fontName.isEmpty {
            return .systemFont(ofSize: size, weight: isBold ? .bold : .medium)
        }
        let base = UIFont(name: fontName, size: size) ?? .systemFont(ofSize: size, weight: isBold ? .bold : .medium)
        if isBold, let boldDescriptor = base.fontDescriptor.withSymbolicTraits(.traitBold) {
            return UIFont(descriptor: boldDescriptor, size: size)
        }
        return base
    }

    private func updateSubtitlePreview() {
        guard let previewLbl = subtitlePreviewLabel, let previewBox = subtitlePreviewBox else { return }
        let colorHex = subtitleStyle.colorHex.uppercased()
        let textColor = Self.subtitleColorPresets.first(where: { $0.hex.uppercased() == colorHex })?.color ?? .white
        let fontSize = max(10.0, min(22.0, 14.0 * CGFloat(subtitleStyle.scale)))
        let font = makePreviewFont(fontName: subtitleStyle.fontName, size: fontSize, isBold: subtitleStyle.isBold)

        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor
        ]

        if subtitleStyle.hasBackgroundBox {
            previewBox.backgroundColor = UIColor.black.withAlphaComponent(0.58)
            switch subtitleStyle.edgeStyle {
            case .outline, .outlineAndShadow:
                attrs[.strokeWidth] = -2.8
                attrs[.strokeColor] = UIColor.black
            case .dropShadow, .none:
                break
            }
        } else {
            previewBox.backgroundColor = .clear
            switch subtitleStyle.edgeStyle {
            case .outline:
                attrs[.strokeWidth] = -3.0
                attrs[.strokeColor] = UIColor.black
            case .dropShadow:
                attrs[.strokeWidth] = -0.8
                attrs[.strokeColor] = UIColor.black.withAlphaComponent(0.55)
                let shadow = NSShadow()
                shadow.shadowOffset = CGSize(width: 1.5, height: 1.8)
                shadow.shadowBlurRadius = 2.0
                shadow.shadowColor = UIColor.black.withAlphaComponent(0.85)
                attrs[.shadow] = shadow
            case .outlineAndShadow:
                attrs[.strokeWidth] = -2.8
                attrs[.strokeColor] = UIColor.black
                let shadow = NSShadow()
                shadow.shadowOffset = CGSize(width: 1.4, height: 1.6)
                shadow.shadowBlurRadius = 1.6
                shadow.shadowColor = UIColor.black.withAlphaComponent(0.80)
                attrs[.shadow] = shadow
            case .none:
                break
            }
        }

        previewLbl.attributedText = NSAttributedString(string: "Contoh tampilan subtitle", attributes: attrs)
    }

    // MARK: - 4. Sleep Timer Sub-Panel

    private func buildSleepTimerPage() {
        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.showsVerticalScrollIndicator = true
        contentContainer.addSubview(scroll)

        let container = UIStackView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.axis = .vertical
        container.spacing = 10
        scroll.addSubview(container)

        let existingRemaining = sleepTimerRemainingProvider()
        if let rem = existingRemaining, rem > 0 {
            let totalMins = max(1, Int(ceil(rem / 60.0)))
            selectedHours = min(5, totalMins / 60)
            selectedMinutes = totalMins % 60
        } else {
            selectedHours = 0
            selectedMinutes = 30
        }

        let statusLbl = UILabel()
        statusLbl.textAlignment = .center
        statusLbl.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        if let rem = existingRemaining, rem > 0 {
            statusLbl.text = "Aktif: \(formatSleepRemaining(rem)) lagi"
            statusLbl.textColor = Self.amberColor
        } else {
            statusLbl.text = "Video otomatis berhenti saat waktu habis"
            statusLbl.textColor = UIColor.white.withAlphaComponent(0.65)
        }
        sleepStatusLabel = statusLbl

        let picker = UIPickerView()
        picker.translatesAutoresizingMaskIntoConstraints = false
        picker.dataSource = self
        picker.delegate = self
        picker.selectRow(selectedHours, inComponent: 0, animated: false)
        picker.selectRow(selectedMinutes, inComponent: 1, animated: false)
        sleepPicker = picker

        let setBtn = UIButton(type: .system)
        setBtn.setTitle("Set", for: .normal)
        setBtn.setTitleColor(.black, for: .normal)
        setBtn.titleLabel?.font = .systemFont(ofSize: 15, weight: .bold)
        setBtn.backgroundColor = Self.amberColor
        setBtn.layer.cornerRadius = 11
        setBtn.heightAnchor.constraint(equalToConstant: 44).isActive = true
        setBtn.addTarget(self, action: #selector(handleSetSleepTimerTapped), for: .touchUpInside)
        sleepSetButton = setBtn

        let cancelBtn = UIButton(type: .system)
        cancelBtn.setTitle("Batalkan Timer", for: .normal)
        cancelBtn.setTitleColor(.systemRed, for: .normal)
        cancelBtn.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        cancelBtn.backgroundColor = UIColor.white.withAlphaComponent(0.08)
        cancelBtn.layer.cornerRadius = 11
        cancelBtn.heightAnchor.constraint(equalToConstant: 40).isActive = true
        cancelBtn.isHidden = (existingRemaining ?? 0) <= 0
        cancelBtn.addTarget(self, action: #selector(handleCancelSleepTimerTapped), for: .touchUpInside)
        sleepCancelButton = cancelBtn

        container.addArrangedSubview(statusLbl)
        container.addArrangedSubview(picker)
        container.addArrangedSubview(setBtn)
        container.addArrangedSubview(cancelBtn)

        picker.heightAnchor.constraint(equalToConstant: 148).isActive = true

        let scrollHeight = scroll.heightAnchor.constraint(equalTo: container.heightAnchor, constant: 26)
        scrollHeight.priority = .defaultLow

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            scrollHeight,

            container.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 12),
            container.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -14),
            container.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 16),
            container.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -16)
        ])

        updateSleepSetButtonState()
    }

    // MARK: - 4. Chapters Sub-Panel

    private func buildChaptersPage() {
        if chapters.isEmpty {
            let emptyLbl = UILabel()
            emptyLbl.translatesAutoresizingMaskIntoConstraints = false
            emptyLbl.text = "Tidak ada babak pada video ini"
            emptyLbl.textColor = UIColor.white.withAlphaComponent(0.65)
            emptyLbl.font = .systemFont(ofSize: 14, weight: .medium)
            emptyLbl.textAlignment = .center
            contentContainer.addSubview(emptyLbl)

            NSLayoutConstraint.activate([
                emptyLbl.topAnchor.constraint(equalTo: contentContainer.topAnchor, constant: 42),
                emptyLbl.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor, constant: -42),
                emptyLbl.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor, constant: 20),
                emptyLbl.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor, constant: -20)
            ])
            return
        }

        let table = UITableView(frame: .zero, style: .plain)
        table.translatesAutoresizingMaskIntoConstraints = false
        table.backgroundColor = .clear
        table.separatorColor = UIColor.white.withAlphaComponent(0.10)
        table.rowHeight = 46
        table.dataSource = self
        table.delegate = self
        table.register(UITableViewCell.self, forCellReuseIdentifier: "ChapterCell")
        chaptersTableView = table
        contentContainer.addSubview(table)

        let preferredTableHeight = min(CGFloat(chapters.count) * 46.0 + 8.0, 290.0)
        let heightConstraint = table.heightAnchor.constraint(equalToConstant: preferredTableHeight)
        heightConstraint.priority = .defaultHigh

        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            table.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
            table.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            heightConstraint
        ])

        if currentChapterIndex >= 0 && currentChapterIndex < chapters.count {
            DispatchQueue.main.async {
                table.scrollToRow(at: IndexPath(row: self.currentChapterIndex, section: 0), at: .middle, animated: false)
            }
        }
    }

    // MARK: - Actions & Formatting

    @objc private func handleBackdropTapped() {
        dismissSheet()
    }

    @objc private func handleCloseButtonTapped() {
        dismissSheet()
    }

    @objc private func handleHeaderBackTapped() {
        renderPage(.mainMenu, animated: true)
    }

    @objc private func handleOpenFilters() {
        renderPage(.videoFilters, animated: true)
    }

    @objc private func handleOpenSubtitleStyle() {
        renderPage(.subtitleStyle, animated: true)
    }

    @objc private func handleOpenSleepTimer() {
        renderPage(.sleepTimer, animated: true)
    }

    @objc private func handleOpenChapters() {
        renderPage(.chapters, animated: true)
    }

    @objc private func handleHeaderResetTapped() {
        switch currentPage {
        case .videoFilters:
            handleResetFiltersTapped()
        case .subtitleStyle:
            subtitleStyle = .default
            refreshSubtitleStyleUI(animated: true)
            onSubtitleStyleChanged?(subtitleStyle)
        default:
            break
        }
    }

    @objc private func handleSubtitleColorTapped(_ sender: UIButton) {
        let idx = sender.tag
        guard idx >= 0 && idx < Self.subtitleColorPresets.count else { return }
        subtitleStyle.colorHex = Self.subtitleColorPresets[idx].hex
        refreshSubtitleStyleUI(animated: false)
        onSubtitleStyleChanged?(subtitleStyle)
    }

    @objc private func handleSubtitleFontTapped(_ sender: UIButton) {
        let idx = sender.tag
        guard idx >= 0 && idx < Self.subtitleFontPresets.count else { return }
        subtitleStyle.fontName = Self.subtitleFontPresets[idx].fontName
        refreshSubtitleStyleUI(animated: false)
        onSubtitleStyleChanged?(subtitleStyle)
    }

    @objc private func handleSubtitleEdgeTapped(_ sender: UIButton) {
        let all = SubtitleEdgeStyle.allCases
        let idx = sender.tag
        guard idx >= 0 && idx < all.count else { return }
        subtitleStyle.edgeStyle = all[idx]
        refreshSubtitleStyleUI(animated: false)
        onSubtitleStyleChanged?(subtitleStyle)
    }

    @objc private func handleSubtitleScaleChanged(_ sender: UISlider) {
        let stepped = max(0.60, min(1.80, (Double(sender.value) * 20.0).rounded() / 20.0))
        sender.setValue(Float(stepped), animated: false)
        guard abs(stepped - subtitleStyle.scale) > 0.001 else { return }
        subtitleStyle.scale = stepped
        let pct = Int((stepped * 100.0).rounded())
        subtitleScaleValueLabel?.text = "\(pct)%"
        subtitleScaleValueLabel?.textColor = abs(stepped - 1.0) < 0.01
            ? UIColor.white.withAlphaComponent(0.65)
            : Self.amberColor
        updateSubtitlePreview()
        onSubtitleStyleChanged?(subtitleStyle)
    }

    @objc private func handleSubtitlePosChanged(_ sender: UISlider) {
        let rounded = max(0, min(20, Int(sender.value.rounded())))
        sender.setValue(Float(rounded), animated: false)
        guard rounded != subtitleStyle.bottomOffset else { return }
        subtitleStyle.bottomOffset = rounded
        subtitlePosValueLabel?.text = rounded == 0 ? "Bawah" : "+\(rounded)%"
        subtitlePosValueLabel?.textColor = rounded == 0
            ? UIColor.white.withAlphaComponent(0.65)
            : Self.amberColor
        onSubtitleStyleChanged?(subtitleStyle)
    }

    @objc private func handleSubtitleBoldChanged(_ sender: UISwitch) {
        subtitleStyle.isBold = sender.isOn
        updateSubtitlePreview()
        onSubtitleStyleChanged?(subtitleStyle)
    }

    @objc private func handleSubtitleBoxChanged(_ sender: UISwitch) {
        subtitleStyle.hasBackgroundBox = sender.isOn
        updateSubtitlePreview()
        onSubtitleStyleChanged?(subtitleStyle)
    }

    @objc private func handleSubtitleOverrideASSChanged(_ sender: UISwitch) {
        subtitleStyle.overrideASSStyles = sender.isOn
        onSubtitleStyleChanged?(subtitleStyle)
    }

    @objc private func handleFilterSliderChanged(_ sender: UISlider) {
        let idx = sender.tag
        guard idx >= 0 && idx < filterSliders.count else { return }
        let rounded = Int(sender.value.rounded())
        sender.setValue(Float(rounded), animated: false)
        let spec = filterSliders[idx]
        filters[keyPath: spec.key] = rounded
        spec.valueLabel.text = formatFilterValue(rounded)
        spec.valueLabel.textColor = rounded == 0 ? UIColor.white.withAlphaComponent(0.65) : Self.amberColor
        onFiltersChanged?(filters)
    }

    @objc private func handleResetFiltersTapped() {
        filters = VideoFilterSettings()
        for item in filterSliders {
            item.slider.setValue(0, animated: true)
            item.valueLabel.text = "0"
            item.valueLabel.textColor = UIColor.white.withAlphaComponent(0.65)
        }
        onFiltersChanged?(filters)
    }

    @objc private func handleSetSleepTimerTapped() {
        let totalSeconds = TimeInterval((selectedHours * 3600) + (selectedMinutes * 60))
        guard totalSeconds > 0 else { return }
        onSetSleepTimer?(totalSeconds)
        dismissSheet()
    }

    @objc private func handleCancelSleepTimerTapped() {
        onCancelSleepTimer?()
        dismissSheet()
    }

    private func updateSleepSetButtonState() {
        let valid = (selectedHours > 0 || selectedMinutes > 0)
        sleepSetButton?.isEnabled = valid
        sleepSetButton?.alpha = valid ? 1.0 : 0.4
    }

    private func dismissSheet() {
        dismiss(animated: true) { [weak self] in
            self?.onDismissed?()
        }
    }

    private func formatFilterValue(_ value: Int) -> String {
        if value > 0 {
            return "+\(value)"
        }
        return "\(value)"
    }

    private func formatSleepRemaining(_ seconds: TimeInterval) -> String {
        let totalMins = max(1, Int(ceil(seconds / 60.0)))
        let h = totalMins / 60
        let m = totalMins % 60
        if h > 0 {
            return m > 0 ? "\(h) j \(m) mnt" : "\(h) jam"
        }
        return "\(m) mnt"
    }
}

// MARK: - Picker, TableView & Backdrop Gesture

extension PlayerOptionsSheetViewController: UIPickerViewDataSource, UIPickerViewDelegate {
    func numberOfComponents(in pickerView: UIPickerView) -> Int {
        return 2
    }

    func pickerView(_ pickerView: UIPickerView, numberOfRowsInComponent component: Int) -> Int {
        return component == 0 ? 6 : 60
    }

    func pickerView(_ pickerView: UIPickerView, attributedTitleForRow row: Int, forComponent component: Int) -> NSAttributedString? {
        let title = (component == 0) ? "\(row) jam" : "\(row) mnt"
        return NSAttributedString(
            string: title,
            attributes: [.foregroundColor: UIColor.white]
        )
    }

    func pickerView(_ pickerView: UIPickerView, didSelectRow row: Int, inComponent component: Int) {
        if component == 0 {
            selectedHours = row
        } else {
            selectedMinutes = row
        }
        updateSleepSetButtonState()
    }
}

extension PlayerOptionsSheetViewController: UITableViewDataSource, UITableViewDelegate {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return chapters.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "ChapterCell", for: indexPath)
        let chapter = chapters[indexPath.row]
        let isActive = (indexPath.row == currentChapterIndex)

        cell.backgroundColor = isActive ? Self.amberColor.withAlphaComponent(0.14) : .clear
        let selectedBg = UIView()
        selectedBg.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        cell.selectedBackgroundView = selectedBg

        var cfg = UIListContentConfiguration.valueCell()
        let rawTitle = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
        cfg.text = rawTitle.isEmpty ? "Babak \(indexPath.row + 1)" : rawTitle
        cfg.secondaryText = AppPreferences.formatClock(chapter.startTime)
        cfg.textProperties.color = isActive ? Self.amberColor : .white
        cfg.textProperties.font = .systemFont(ofSize: 14, weight: isActive ? .bold : .medium)
        cfg.secondaryTextProperties.color = isActive ? Self.amberColor : UIColor.white.withAlphaComponent(0.65)
        cfg.secondaryTextProperties.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        if isActive {
            cfg.image = UIImage(systemName: "play.fill")
            cfg.imageProperties.tintColor = Self.amberColor
        }
        cell.contentConfiguration = cfg
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let chapter = chapters[indexPath.row]
        onSelectChapter?(chapter)
        dismissSheet()
    }
}

extension PlayerOptionsSheetViewController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let loc = touch.location(in: view)
        return !panelView.frame.contains(loc)
    }
}
