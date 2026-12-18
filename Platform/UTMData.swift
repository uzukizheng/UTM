//
// Copyright © 2020 osy. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
#if canImport(AltKit) && WITH_JIT
import AltKit
#endif
#if WITH_SERVER || WITH_REMOTE || os(macOS)
import Combine
#endif
import SwiftCopyfile

#if WITH_REMOTE
import CocoaSpiceNoUsb
typealias ConcreteVirtualMachine = UTMRemoteSpiceVirtualMachine
#else
typealias ConcreteVirtualMachine = UTMQemuVirtualMachine
#endif

enum AlertItem: Identifiable {
    case message(String)
    case localizedMessage(LocalizedStringKey)
    case downloadUrl(URL)

    var id: Int {
        switch self {
        case .downloadUrl(let url):
            return url.hashValue
        case .message(let message):
            return message.hashValue
        case .localizedMessage(let message):
            return message.localizedString.hashValue
        }
    }
}

@MainActor class UTMData: ObservableObject {
    
    /// Sandbox location for storing .utm bundles
    nonisolated static var defaultStorageUrl: URL {
        #if DEBUG
        if let override = storageUrlOverride {
            return override
        }
        #endif
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    #if DEBUG
    /// Replaces the storage location so tests keep their bundles in a directory they own.
    nonisolated(unsafe) static var storageUrlOverride: URL?
    #endif
    
    /// View: show VM settings
    @Published var showSettingsModal: Bool
    
    /// View: show new VM wizard
    @Published var showNewVMSheet: Bool
    
    /// View: show an alert message
    @Published var alertItem: AlertItem?

    /// View: show busy spinner
    @Published var busy: Bool
    
    /// View: show a percent progress in the busy spinner
    @Published var busyProgress: Float?

    /// View: currently selected VM
    @Published var selectedVM: VMData?
    
    /// View: all VMs listed, we save a bookmark to each when array is modified
    @Published private(set) var virtualMachines: [VMData] {
        didSet {
            listSaveToDefaults()
        }
    }
    
    /// View: all pending VMs listed (ZIP and IPSW downloads)
    @Published private(set) var pendingVMs: [UTMPendingVirtualMachine]
    
    #if os(macOS)
    /// View controller for every VM currently active
    var vmWindows: [VMData: Any] = [:]

    /// UTM on another Mac that this one connects to, once the user asks to: the virtual machines there are listed
    /// after this Mac's own.
    @Published private(set) var remoteData: UTMRemoteData?

    private var remoteDataObservers: [AnyCancellable] = []
    #else
    /// View controller for currently active VM
    var vmVC: Any?
    
    /// View state for active VM primary display
    @State var vmPrimaryWindowState: VMWindowState?
    #endif
    
    /// Shortcut for accessing FileManager.default
    nonisolated private var fileManager: FileManager {
        FileManager.default
    }
    
    /// Shortcut for accessing storage URL from instance
    nonisolated private var documentsURL: URL {
        UTMData.defaultStorageUrl
    }

    #if WITH_SERVER
    /// Remote access server
    private(set) var remoteServer: UTMRemoteServer!

    /// Listeners for remote access
    private var remoteChangeListeners: [VMData: Set<AnyCancellable>] = [:]

    /// Listener for list changes
    private var listChangedListener: AnyCancellable?
    #endif

    /// Queue to run `busyWork` tasks
    private var busyQueue: DispatchQueue

    /// Whether the list is of the virtual machines of UTM on another Mac: it is not saved here, and
    /// the remote server does not offer it to clients.
    var isRemoteList: Bool {
        false
    }
    
    init() {
        self.busyQueue = DispatchQueue(label: "UTM Busy Queue", qos: .userInitiated)
        self.showSettingsModal = false
        self.showNewVMSheet = false
        self.busy = false
        self.virtualMachines = []
        self.pendingVMs = []
        self.selectedVM = nil
        #if WITH_SERVER
        if !isRemoteList {
            self.remoteServer = UTMRemoteServer(data: self)
            beginObservingChanges()
        }
        #endif
        listLoadFromDefaults()
    }
    
    // MARK: - VM listing
    
    /// Re-loads UTM bundles from default path
    ///
    /// This removes stale entries (deleted/not accessible) and duplicate entries
    func listRefresh() async {
        // create Documents directory if it doesn't exist
        if !fileManager.fileExists(atPath: Self.defaultStorageUrl.path) {
            try? fileManager.createDirectory(at: Self.defaultStorageUrl, withIntermediateDirectories: false)
        }
        // wrap stale VMs
        var list = virtualMachines
        for i in list.indices.reversed() {
            let vm = list[i]
            if let registryEntry = vm.registryEntry, !fileManager.fileExists(atPath: registryEntry.package.path) {
                list[i] = VMData(from: registryEntry)
            }
        }
        // now look for and add new VMs in default storage
        do {
            let files = try fileManager.contentsOfDirectory(at: UTMData.defaultStorageUrl, includingPropertiesForKeys: [.isDirectoryKey, .fileResourceIdentifierKey], options: .skipsHiddenFiles)
            let newFiles = files.filter { newFile in
                !list.contains { existingVM in
                    isSameFile(existingVM.pathUrl, as: newFile)
                }
            }
            for file in newFiles {
                guard try file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory ?? false else {
                    continue
                }
                guard ConcreteVirtualMachine.isVirtualMachine(url: file) else {
                    continue
                }
                await Task.yield()
                if let vm = try? VMData(url: file) {
                    if uuidHasCollision(with: vm, in: list) {
                        if let index = list.firstIndex(where: { !$0.isLoaded && $0.id == vm.id }) {
                            // we have a stale VM with the same UUID, so we replace that entry with this one
                            list[index] = vm
                            // update the registry with the new bookmark
                            try? await vm.wrapped!.updateRegistryFromConfig()
                            continue
                        } else {
                            // duplicate is not stale so we need a new UUID
                            uuidRegenerate(for: vm)
                        }
                    }
                    list.insert(vm, at: 0)
                } else {
                    logger.error("Failed to create object for \(file)")
                }
            }
        } catch {
            logger.error("\(error.localizedDescription)")
        }
        // replace the VM list with our new one
        if virtualMachines != list {
            listReplace(with: list)
        }
        // prune the registry
        let uuids = list.compactMap({ $0.registryEntry?.uuid.uuidString })
        UTMRegistry.shared.prune(exceptFor: Set(uuids))
    }
    
    /// Load VM list (and order) from persistent storage
    fileprivate func listLoadFromDefaults() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "VMList") == nil else {
            listLegacyLoadFromDefaults()
            // fix collisions
            for vm in virtualMachines {
                if uuidHasCollision(with: vm) {
                    uuidRegenerate(for: vm)
                }
            }
            // delete legacy
            defaults.removeObject(forKey: "VMList")
            return
        }
        // registry entry list
        guard let list = defaults.stringArray(forKey: "VMEntryList") else {
            return
        }
        let virtualMachines: [VMData] = list.uniqued().compactMap { uuidString in
            guard let entry = UTMRegistry.shared.entry(for: uuidString) else {
                return nil
            }
            let vm = VMData(from: entry)
            do {
                try vm.load()
            } catch {
                logger.error("Error loading '\(entry.uuid)': \(error)")
            }
            return vm
        }
        listReplace(with: virtualMachines)
    }
    
    /// Load VM list (and order) from persistent storage (legacy)
    private func listLegacyLoadFromDefaults() {
        let defaults = UserDefaults.standard
        // legacy path list
        if let files = defaults.array(forKey: "VMList") as? [String] {
            let virtualMachines = files.uniqued().compactMap({ file in
                let url = documentsURL.appendingPathComponent(file, isDirectory: true)
                if let vm = try? VMData(url: url) {
                    return vm
                } else {
                    return nil
                }
            })
            listReplace(with: virtualMachines)
        }
        // bookmark list
        if let list = defaults.array(forKey: "VMList") {
            let virtualMachines = list.compactMap { item in
                let vm: VMData?
                if let bookmark = item as? Data {
                    vm = VMData(bookmark: bookmark)
                } else if let dict = item as? [String: Any] {
                    vm = VMData(from: dict)
                } else {
                    vm = nil
                }
                try? vm?.load()
                return vm
            }
            listReplace(with: virtualMachines)
        }
    }
    
    /// Save VM list (and order) to persistent storage
    private func listSaveToDefaults() {
        guard !isRemoteList else {
            return
        }
        let defaults = UserDefaults.standard
        let wrappedVMs = virtualMachines.map { $0.id.uuidString }
        defaults.set(wrappedVMs, forKey: "VMEntryList")
    }
    
    /// Replace current VM list with a new list
    /// - Parameter vms: List to replace with
    fileprivate func listReplace(with vms: [VMData]) {
        virtualMachines.forEach({ endObservingChanges(for: $0) })
        virtualMachines = vms
        vms.forEach({ beginObservingChanges(for: $0) })
        if let vm = selectedVM, !vms.contains(where: { $0 == vm }) {
            selectedVM = nil
        }
    }
    
    /// Add VM to list
    /// - Parameter vm: VM to add
    /// - Parameter at: Optional index to add to, otherwise will be added to the end
    private func listAdd(vm: VMData, at index: Int? = nil) {
        if uuidHasCollision(with: vm) {
            uuidRegenerate(for: vm)
        }
        if let index = index {
            virtualMachines.insert(vm, at: index)
        } else {
            virtualMachines.append(vm)
        }
        beginObservingChanges(for: vm)
    }
    
    /// Select VM in list
    /// - Parameter vm: VM to select
    public func listSelect(vm: VMData) {
        selectedVM = vm
    }

    #if os(macOS)
    /// The client for UTM on another Mac, made the first time it is asked for.
    func remoteClientData() -> UTMRemoteData {
        if let remoteData = remoteData {
            return remoteData
        }
        let remoteData = UTMRemoteData()
        remoteDataObservers = [
            // the other Mac's list is shown in this window, and so are its errors
            remoteData.$alertItem.compactMap({ $0 }).sink { [weak self] item in
                self?.alertItem = item
            },
            // a virtual machine that is no longer listed is no longer selected
            remoteData.$virtualMachines.sink { [weak self] vms in
                if let self = self, let selected = self.selectedVM, selected.isRemote, !vms.contains(selected) {
                    self.selectedVM = nil
                }
            },
        ]
        self.remoteData = remoteData
        return remoteData
    }
    #endif
    
    /// Remove a VM from list
    /// - Parameter vm: VM to remove
    /// - Returns: Index of item removed or nil if already removed
    @discardableResult public func listRemove(vm: VMData) -> Int? {
        let index = virtualMachines.firstIndex(of: vm)
        endObservingChanges(for: vm)
        if let index = index {
            virtualMachines.remove(at: index)
        }
        if vm == selectedVM {
            selectedVM = nil
        }
        vm.isDeleted = true // alert views to update
        return index
    }
    
    /// Add pending VM to list
    /// - Parameter pendingVM: Pending VM to add
    /// - Parameter at: Optional index to add to, otherwise will be added to the end
    private func listAdd(pendingVM: UTMPendingVirtualMachine, at index: Int? = nil) {
        if let index = index {
            pendingVMs.insert(pendingVM, at: index)
        } else {
            pendingVMs.append(pendingVM)
        }
    }
    
    /// Remove pending VM from list
    /// - Parameter pendingVM: Pending VM to remove
    /// - Returns: Index of item removed or nil if already removed
    @discardableResult private func listRemove(pendingVM: UTMPendingVirtualMachine) -> Int? {
        let index = pendingVMs.firstIndex(where: { $0.id == pendingVM.id })
        if let index = index {
            pendingVMs.remove(at: index)
        }
        return index
    }
    
    /// Move items in VM list
    /// - Parameters:
    ///   - fromOffsets: Offsets from move from
    ///   - toOffset: Offsets to move to
    func listMove(fromOffsets: IndexSet, toOffset: Int) {
        virtualMachines.move(fromOffsets: fromOffsets, toOffset: toOffset)
    }
    
    // MARK: - New name
    
    /// Generate a unique VM name
    /// - Parameter base: Base name
    /// - Returns: Unique name for a non-existing item in the default storage path
    nonisolated func newDefaultVMName(base: String = NSLocalizedString("Virtual Machine", comment: "UTMData")) -> String {
        let nameForId = { (i: Int) in i <= 1 ? base : "\(base) \(i)" }
        for i in 1..<1000 {
            let name = nameForId(i)
            let file = ConcreteVirtualMachine.virtualMachinePath(for: name, in: documentsURL)
            if !fileManager.fileExists(atPath: file.path) {
                return name
            }
        }
        return ProcessInfo.processInfo.globallyUniqueString
    }
    
    /// Generate a filename for an imported file, avoiding duplicate names
    /// - Parameters:
    ///   - sourceUrl: Source image where name will come from
    ///   - destUrl: Destination directory where duplicates will be checked
    ///   - withExtension: Optionally change the file extension
    /// - Returns: Unique filename that is not used in the destUrl
    nonisolated static func newImage(from sourceUrl: URL, to destUrl: URL, withExtension: String? = nil) -> URL {
        let name = sourceUrl.deletingPathExtension().lastPathComponent
        let ext = withExtension ?? sourceUrl.pathExtension
        let strFromInt = { (i: Int) in i == 1 ? "" : "-\(i)" }
        for i in 1..<1000 {
            let attempt = "\(name)\(strFromInt(i))"
            let attemptUrl = destUrl.appendingPathComponent(attempt).appendingPathExtension(ext)
            if !FileManager.default.fileExists(atPath: attemptUrl.path) {
                return attemptUrl
            }
        }
        repeat {
            let attempt = UUID().uuidString
            let attemptUrl = destUrl.appendingPathComponent(attempt).appendingPathExtension(ext)
            if !FileManager.default.fileExists(atPath: attemptUrl.path) {
                return attemptUrl
            }
        } while true
    }
    
    // MARK: - Other view states
    
    private func setBusyIndicator(_ busy: Bool) {
        self.busy = busy
    }
    
    func showErrorAlert(message: String) {
        alertItem = .message(message)
    }

    func showLocalizedErrorAlert(_ message: LocalizedStringKey) {
        alertItem = .localizedMessage(message)
    }

    func newVM() {
        showSettingsModal = false
        showNewVMSheet = true
    }
    
    func showSettingsForCurrentVM() {
        #if os(iOS) || os(visionOS)
        // SwiftUI bug: cannot show modal at the same time as changing selected VM or it breaks
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) {
            self.showSettingsModal = true
        }
        #else
        showSettingsModal = true
        #endif
    }
    
    // MARK: - VM operations
    
    /// Save an existing VM to disk
    /// - Parameter vm: VM to save
    func save(vm: VMData) async throws {
        #if WITH_SERVER
        let savedName = vm.registryEntry?.name
        #endif
        let savedPath = vm.pathUrl
        defer {
            // a rename moves it, even when the save then fails
            if vm.pathUrl != savedPath {
                rekey(movedVM: vm)
            }
        }
        do {
            try await vm.save()
            #if WITH_SERVER
            if let qemuConfig = vm.config as? UTMQemuConfiguration {
                await remoteServer?.broadcast { remote in
                    try await remote.qemuConfigurationHasChanged(id: vm.id, configuration: qemuConfig)
                }
            }
            if vm.registryEntry?.name != savedName {
                // renamed, it keeps its ID: told the list has changed, a client asks again about what it lists
                let ids = virtualMachines.map({ $0.id })
                await remoteServer?.broadcast { remote in
                    try await remote.listHasChanged(ids: ids)
                }
            }
            #endif
        } catch {
            // refresh the VM object as it is now stale
            let origError = error
            do {
                try discardChanges(for: vm)
            } catch {
                // if we can't discard changes, recreate the VM from scratch
                let path = vm.pathUrl
                guard let newVM = try? VMData(url: path) else {
                    logger.debug("Cannot create new object for \(path.path)")
                    throw origError
                }
                let index = listRemove(vm: vm)
                listAdd(vm: newVM, at: index)
                listSelect(vm: newVM)
            }
            throw origError
        }
    }
    
    /// Discard changes to VM configuration
    /// - Parameter vm: VM configuration to discard
    func discardChanges(for vm: VMData) throws {
        if let wrapped = vm.wrapped {
            try wrapped.reload(from: nil)
            if uuidHasCollision(with: vm) {
                wrapped.changeUuid(to: UUID(), name: nil, copyingEntry: vm.registryEntry)
            }
        }
    }
    
    /// Save a new VM to disk
    /// - Parameters:
    ///   - config: New VM configuration
    func create<Config: UTMConfiguration>(config: Config) async throws -> VMData {
        guard !virtualMachines.contains(where: { !$0.isShortcut && $0.config?.information.name == config.information.name }) else {
            throw UTMDataError.virtualMachineAlreadyExists
        }
        let vm = try VMData(creatingFromConfig: config, destinationUrl: Self.defaultStorageUrl)
        do {
            try await save(vm: vm)
        } catch {
            if isDirectoryEmpty(vm.pathUrl) {
                try? fileManager.removeItem(at: vm.pathUrl)
            }
            throw error
        }
        listAdd(vm: vm)
        listSelect(vm: vm)
        return vm
    }
    
    /// Delete a VM from disk
    /// - Parameter vm: VM to delete
    /// - Returns: Index of item removed in VM list or nil if not in list
    @discardableResult func delete(vm: VMData, alsoRegistry: Bool = true) async throws -> Int? {
        if vm.isLoaded {
            try fileManager.removeItem(at: vm.pathUrl)
        }
        
        // close any open window
        close(vm: vm)
        
        if alsoRegistry, let registryEntry = vm.registryEntry {
            UTMRegistry.shared.remove(entry: registryEntry)
        }
        return listRemove(vm: vm)
    }
    
    /// Save a copy of the VM and all data to default storage location
    /// - Parameter vm: VM to clone
    /// - Returns: The new VM
    @discardableResult func clone(vm: VMData) async throws -> VMData {
        let newName: String = newDefaultVMName(base: vm.detailsTitleLabel)
        let newPath = ConcreteVirtualMachine.virtualMachinePath(for: newName, in: documentsURL)
        let isRegenerateMACOnClone = UserDefaults.standard.bool(forKey: "IsRegenerateMACOnClone")

        try await copyItemWithCopyfile(at: vm.pathUrl, to: newPath)
        guard let newVM = try? VMData(url: newPath) else {
            throw UTMDataError.cloneFailed
        }
        newVM.wrapped!.changeUuid(to: UUID(), name: newName, copyingEntry: nil)
        if isRegenerateMACOnClone {
            if let config = newVM.wrapped!.config as? UTMQemuConfiguration {
                for i in config.networks.indices {
                    config.networks[i].macAddress = UTMQemuConfigurationNetwork.randomMacAddress()
                }
            }
            #if os(macOS)
            if let config = newVM.wrapped!.config as? UTMAppleConfiguration {
                config.networks = config.networks.map { network in
                    var network = network
                    network.macAddress = UTMAppleConfigurationNetwork.randomMacAddress()
                    return network
                }
            }
            #endif
        }
        try await newVM.save()
        var index = virtualMachines.firstIndex(of: vm)
        if index != nil {
            index! += 1
        }
        listAdd(vm: newVM, at: index)
        listSelect(vm: newVM)
        return newVM
    }
    
    /// Save a copy of the VM and all data to arbitary location
    /// - Parameters:
    ///   - vm: VM to copy
    ///   - url: Location to copy to (must be writable)
    func export(vm: VMData, to url: URL) async throws {
        let sourceUrl = vm.pathUrl
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
        try await copyItemWithCopyfile(at: sourceUrl, to: url)
    }
    
    /// Save a copy of the VM and all data to arbitary location and delete the original data
    /// - Parameters:
    ///   - vm: VM to move
    ///   - url: Location to move to (must be writable)
    func move(vm: VMData, to url: URL) async throws {
        try await export(vm: vm, to: url)
        guard let newVM = try? VMData(url: url) else {
            throw UTMDataError.shortcutCreationFailed
        }
        try await newVM.wrapped!.updateRegistryFromConfig()
        
        let oldSelected = selectedVM
        let index = try await delete(vm: vm, alsoRegistry: false)
        listAdd(vm: newVM, at: index)
        if oldSelected == vm {
            listSelect(vm: newVM)
        }
    }
    
    /// Open settings modal
    /// - Parameter vm: VM to edit settings
    func edit(vm: VMData) {
        listSelect(vm: vm)
        showNewVMSheet = false
        showSettingsForCurrentVM()
    }
    
    /// Copy configuration but not data from existing VM to a new VM
    /// - Parameter vm: Existing VM to copy configuration from
    func template(vm: VMData) async throws {
        let copy = try UTMQemuConfiguration.load(from: vm.pathUrl)
        if let copy = copy as? UTMQemuConfiguration {
            copy.information.name = self.newDefaultVMName(base: copy.information.name)
            copy.information.uuid = UUID()
            copy.drives = []
            _ = try await create(config: copy)
        }
        #if os(macOS)
        if let copy = copy as? UTMAppleConfiguration {
            copy.information.name = self.newDefaultVMName(base: copy.information.name)
            copy.information.uuid = UUID()
            copy.drives = []
            _ = try await create(config: copy)
        }
        if let copy = copy as? UTMKVMConfiguration {
            copy.information.name = self.newDefaultVMName(base: copy.information.name)
            copy.information.uuid = UUID()
            _ = try await create(config: copy)
        }
        #endif
        showSettingsForCurrentVM()
    }
    
    // MARK: - File I/O related
    
    /// Calculate total size of VM and data
    /// - Parameter vm: VM to calculate size
    /// - Returns: Size in bytes
    func computeSize(for vm: VMData) async -> Int64 {
        return computeSize(recursiveFor: vm.pathUrl)
    }

    private func computeSize(recursiveFor url: URL) -> Int64 {
        guard let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else {
            logger.error("failed to create enumerator for \(url)")
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let resourceValues = try? fileURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey]), let size = resourceValues.totalFileAllocatedSize else {
                continue
            }
            total += Int64(size)
        }
        return total
    }
    
    /// Calculate size of a single file URL
    /// - Parameter url: File URL
    /// - Returns: Size in bytes
    func computeSize(for url: URL) -> Int64 {
        if let resourceValues = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]), let size = resourceValues.totalFileAllocatedSize {
            return Int64(size)
        } else {
            return 0
        }
    }
    
    /// Compare two files and sees if they are the same
    /// - Parameters:
    ///   - url1: first file
    ///   - url2: second file
    /// - Returns: If they are the same file
    func isSameFile(_ url1: URL, as url2: URL) -> Bool {
        if let id1 = try? url1.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
           let id2 = try? url2.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier {
            return id1.isEqual(id2)
        }
        return url1.standardizedFileURL == url2.standardizedFileURL
    }

    /// Handles UTM file URLs
    ///
    /// If .utm is already in the list, select it
    /// If .utm is in the Inbox directory, move it to the default storage
    /// Otherwise we create a shortcut (default for macOS) or a copy (default for iOS)
    /// - Parameter url: File URL to read from
    /// - Parameter asShortcut: Create a shortcut rather than a copy
    func importUTM(from url: URL, asShortcut: Bool = true) async throws {
        guard url.isFileURL else { return }
        let isScopedAccess = url.startAccessingSecurityScopedResource()
        defer {
            if isScopedAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        logger.info("importing: \(url)")
        // attempt to turn temp URL to presistent bookmark early otherwise,
        // when stopAccessingSecurityScopedResource() is called, we lose access
        let bookmark = try url.persistentBookmarkData()
        let url = try URL(resolvingPersistentBookmarkData: bookmark)
        let fileBasePath = url.deletingLastPathComponent()
        let fileName = url.lastPathComponent
        let dest = documentsURL.appendingPathComponent(fileName, isDirectory: true)
        if let vm = virtualMachines.first(where: { vm -> Bool in
            return vm.isLoaded && isSameFile(vm.pathUrl, as: url)
        }) {
            logger.info("found existing vm!")
            listSelect(vm: vm)
            return
        }
        // check if VM is valid
        guard let opened = try? VMData(url: url) else {
            throw UTMDataError.importFailed
        }
        let isInbox = fileBasePath.resolvingSymlinksInPath().path == documentsURL.appendingPathComponent("Inbox", isDirectory: true).path
        // an unavailable VM (its saved bookmark did not resolve at launch) is replaced by the one
        // just opened, with a new bookmark, or it would be unavailable again after the next launch
        if asShortcut && !isInbox, let index = virtualMachines.firstIndex(where: { !$0.isLoaded && $0.id == opened.id }) {
            logger.info("replacing unavailable vm")
            endObservingChanges(for: virtualMachines[index])
            virtualMachines[index] = opened
            beginObservingChanges(for: opened)
            try? await opened.wrapped?.updateRegistryFromConfig()
            // the launcher's bookmark was made from the one that failed
            opened.registryEntry?.package.remoteBookmark = nil
            listSelect(vm: opened)
            warnIfCustomArguments(in: opened)
            return
        }
        let vm: VMData?
        if isInbox {
            logger.info("moving from Inbox")
            try fileManager.moveItem(at: url, to: dest)
            vm = try VMData(url: dest)
        } else if asShortcut {
            logger.info("loading as a shortcut")
            vm = try VMData(url: url)
        } else {
            logger.info("copying to Documents")
            try fileManager.copyItem(at: url, to: dest)
            vm = try VMData(url: dest)
        }
        guard let vm = vm else {
            throw UTMDataError.importParseFailed
        }
        listAdd(vm: vm)
        listSelect(vm: vm)
        warnIfCustomArguments(in: vm)
    }

    /// Warn the user if a VM from an untrusted source has custom QEMU arguments
    /// - Parameter vm: Imported or downloaded VM
    private func warnIfCustomArguments(in vm: VMData) {
        if let qemuConfig = vm.wrapped?.config as? UTMQemuConfiguration, !qemuConfig.qemu.additionalArguments.isEmpty {
            showLocalizedErrorAlert("This virtual machine uses custom QEMU arguments which is potentially dangerous and can cause damage to your machine. You should only run this virtual machine if you trust it.")
        }
    }
    
    /// Handles UTM file URLs similar to importUTM, with few differences
    ///
    /// Always creates new VM (no shortcuts)
    /// Copies VM file with a unique name to default storage (to avoid duplicates)
    /// Returns VM data Object (to access UUID)
    /// - Parameter url: File URL to read from
    func importNewUTM(from url: URL) async throws -> VMData {
        guard url.isFileURL else {
            throw UTMDataError.importFailed
        }
        let isScopedAccess = url.startAccessingSecurityScopedResource()
        defer {
            if isScopedAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }
        
        logger.info("importing: \(url)")
        // attempt to turn temp URL to presistent bookmark early otherwise,
        // when stopAccessingSecurityScopedResource() is called, we lose access
        let bookmark = try url.persistentBookmarkData()
        let url = try URL(resolvingPersistentBookmarkData: bookmark)
        
        // get unique filename, for every import we create a new VM
        let newUrl = UTMData.newImage(from: url, to: documentsURL)
        let fileName = newUrl.lastPathComponent
        // create destination name (default storage + file name)
        let dest =  documentsURL.appendingPathComponent(fileName, isDirectory: true)
        
        // check if VM is valid
        guard let _ = try? VMData(url: url) else {
            throw UTMDataError.importFailed
        }
        
        // Copy file to documents
        let vm: VMData?
        logger.info("copying to Documents")
        try fileManager.copyItem(at: url, to: dest)
        vm = try VMData(url: dest)
        
        guard let vm = vm else {
            throw UTMDataError.importParseFailed
        }

        // Add vm to the list
        listAdd(vm: vm)
        listSelect(vm: vm)
        
        return vm
    }

    private func copyItemWithCopyfile(at srcURL: URL, to dstURL: URL) async throws {
        let totalSize = computeSize(recursiveFor: srcURL)
        var lastUpdate = Date()
        var lastProgress: CopyManager.Progress?
        var copiedSize: Int64 = 0
        defer {
            busyProgress = nil
        }
        for try await progress in CopyManager.default.copyItemProgress(at: srcURL, to: dstURL, flags: [.all, .recursive, .clone, .dataSparse]) {
            if let _lastProgress = lastProgress, _lastProgress.srcPath != _lastProgress.srcPath {
                copiedSize += _lastProgress.bytesCopied
                lastProgress = progress
            } else {
                lastProgress = progress
            }
            if totalSize > 0 && lastUpdate.timeIntervalSinceNow < -1 {
                lastUpdate = Date()
                let completed = Float(copiedSize + progress.bytesCopied) / Float(totalSize)
                busyProgress = completed > 1.0 ? 1.0 : completed
            }
        }
    }

    private func isDirectoryEmpty(_ pathURL: URL) -> Bool {
        guard let enumerator = fileManager.enumerator(at: pathURL, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return false
        }
        for case let itemURL as URL in enumerator {
            let isDirectory = (try? itemURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if !isDirectory {
                return false
            }
        }
        // if we get here, we only found empty directories
        return true
    }

    // MARK: - Downloading VMs
    
    #if os(macOS) && arch(arm64)
    /// Create a new VM using configuration and downloaded IPSW
    /// - Parameter config: Apple VM configuration
    func downloadIPSW(using config: UTMAppleConfiguration) async {
        let task = UTMDownloadIPSWTask(for: config)
        guard !virtualMachines.contains(where: { !$0.isShortcut && $0.config?.information.name == config.information.name }) else {
            showErrorAlert(message: NSLocalizedString("An existing virtual machine already exists with this name.", comment: "UTMData"))
            return
        }
        listAdd(pendingVM: task.pendingVM)
        Task {
            do {
                if let wrapped = try await task.download() {
                    let vm = VMData(wrapping: wrapped)
                    try await self.save(vm: vm)
                    listAdd(vm: vm)
                }
            } catch {
                showErrorAlert(message: error.localizedDescription)
            }
            listRemove(pendingVM: task.pendingVM)
        }
    }
    #endif

    /// Create a new VM by downloading a .zip and extracting it
    /// - Parameter components: Download URL components
    /// - Returns: Task that finishes once the VM is added or the download failed
    @discardableResult
    func downloadUTMZip(from url: URL) -> Task<Void, Never> {
        let task = UTMDownloadVMTask(for: url)
        listAdd(pendingVM: task.pendingVM)
        return Task {
            do {
                if let wrapped = try await task.download() {
                    let vm = VMData(wrapping: wrapped)
                    try await self.save(vm: vm)
                    listAdd(vm: vm)
                    listSelect(vm: vm)
                    warnIfCustomArguments(in: vm)
                }
            } catch {
                showErrorAlert(message: error.localizedDescription)
            }
            listRemove(pendingVM: task.pendingVM)
        }
    }

    /// Mount the Windows guest tools, downloading them first when they are missing or out of date
    /// - Parameters:
    ///   - vm: Virtual machine to mount the tools in
    ///   - isWaitingForDownload: Return once downloaded tools are mounted instead of downloading in the background
    func mountWindowsSupportTools(for vm: any UTMSpiceVirtualMachine, isWaitingForDownload: Bool = false) async throws {
        let task = UTMDownloadSupportToolsTask(for: vm)
        if await task.hasExistingSupportTools {
            _ = try await task.mountTools()
        } else if isWaitingForDownload {
            try await task.validateMount()
            listAdd(pendingVM: task.pendingVM)
            defer {
                listRemove(pendingVM: task.pendingVM)
            }
            guard try await task.download() != nil else {
                throw UTMDownloadSupportToolsTaskError.downloadCancelled
            }
        } else {
            listAdd(pendingVM: task.pendingVM)
            Task {
                do {
                    _ = try await task.download()
                } catch {
                    showErrorAlert(message: error.localizedDescription)
                }
                listRemove(pendingVM: task.pendingVM)
            }
        }
    }

    #if os(macOS)
    @available(macOS 15, *)
    private func mountMacSupportTools(for vm: UTMAppleVirtualMachine) async throws {
        let task = UTMDownloadMacSupportToolsTask(for: vm)
        if await task.hasExistingSupportTools {
            _ = try await task.mountTools()
        } else {
            listAdd(pendingVM: task.pendingVM)
            Task {
                do {
                    _ = try await task.download()
                } catch {
                    showErrorAlert(message: error.localizedDescription)
                }
                listRemove(pendingVM: task.pendingVM)
            }
        }
    }
    #endif

    func mountSupportTools(for vm: any UTMVirtualMachine) async throws {
        if let vm = vm as? any UTMSpiceVirtualMachine {
            return try await mountWindowsSupportTools(for: vm)
        }
        #if os(macOS)
        if #available(macOS 15, *), let vm = vm as? UTMAppleVirtualMachine, vm.config.system.boot.operatingSystem == .macOS {
            return try await mountMacSupportTools(for: vm)
        }
        #endif
        throw UTMDataError.unsupportedBackend
    }
    
    /// Cancel a download and discard any data
    /// - Parameter pendingVM: Pending VM to cancel
    func cancelDownload(for pendingVM: UTMPendingVirtualMachine) {
        pendingVM.cancel()
    }
    
    // MARK: - Reclaim space
    
    #if !WITH_REMOTE
    /// Reclaim empty space in a file by (re)-converting it to QCOW2
    ///
    /// This will overwrite driveUrl with the converted file on success!
    /// - Parameter driveUrl: Original drive to convert
    /// - Parameter isCompressed: Compress existing data
    func reclaimSpace(for driveUrl: URL, withCompression isCompressed: Bool = false) async throws {
        // converting leaves the snapshots in the image behind, and a suspended state is one of them
        guard try await UTMQemuImage.snapshots(image: driveUrl).isEmpty else {
            throw UTMDataError.driveHasSnapshots
        }
        let baseUrl = driveUrl.deletingLastPathComponent()
        let dstUrl = Self.newImage(from: driveUrl, to: baseUrl, withExtension: "qcow2")
        defer {
            busyProgress = nil
        }
        try await UTMQemuImage.convert(from: driveUrl, toQcow2: dstUrl, withCompression: isCompressed) { progress in
            Task { @MainActor in
                self.busyProgress = progress / 100
            }
        }
        busyProgress = nil
        do {
            try fileManager.replaceItem(at: driveUrl, withItemAt: dstUrl, backupItemName: nil, resultingItemURL: nil)
        } catch {
            // on failure delete the converted file
            try? fileManager.removeItem(at: dstUrl)
            throw error
        }
    }
    
    func qcow2DriveSize(for driveUrl: URL) async -> Int64 {
        return (try? await UTMQemuImage.size(image: driveUrl)) ?? 0
    }

    func resizeQcow2Drive(for driveUrl: URL, sizeInMib: Int) async throws {
        let bytesinMib = 1048576
        try await UTMQemuImage.resize(image: driveUrl, size: UInt64(sizeInMib * bytesinMib))
    }
    #endif

    #if os(macOS)
    @available(macOS 14, *)
    func appleDriveInfo(for driveUrl: URL) -> (format: String?, size: Int64?) {
        guard let info = try? UTMAppleDiskImage.info(for: driveUrl) else {
            return (nil, nil)
        }
        return (info.format.localizedDescription, info.size)
    }

    @available(macOS 14, *)
    func resizeAppleDrive(for driveUrl: URL, sizeInMib: Int) throws {
        try UTMAppleDiskImage.resize(driveUrl, toSizeMib: sizeInMib)
    }
    #endif
    
    // MARK: - UUID migration
    
    private func uuidHasCollision(with vm: VMData) -> Bool {
        return uuidHasCollision(with: vm, in: virtualMachines)
    }
    
    private func uuidHasCollision(with vm: VMData, in list: [VMData]) -> Bool {
        for otherVM in list {
            if otherVM == vm {
                return false
            } else if let lhs = otherVM.registryEntry?.uuid, let rhs = vm.registryEntry?.uuid, lhs == rhs {
                return true
            }
        }
        return false
    }
    
    private func uuidRegenerate(for vm: VMData) {
        guard let vm = vm.wrapped else {
            return
        }
        vm.changeUuid(to: UUID(), name: nil, copyingEntry: vm.registryEntry)
    }

    // MARK: - Change listener

    private func beginObservingChanges() {
        #if WITH_SERVER
        listChangedListener = $virtualMachines.sink { vms in
            Task {
                await self.remoteServer.broadcast { remote in
                    try await remote.listHasChanged(ids: vms.map({ $0.id }))
                }
            }
        }
        #endif
    }

    private func beginObservingChanges(for vm: VMData) {
        #if WITH_SERVER
        guard remoteServer != nil else {
            // a remote list has no clients to tell
            return
        }
        var observers = Set<AnyCancellable>()
        let registryEntry = vm.registryEntry
        observers.insert(vm.objectWillChange.sink { [self] _ in
            // reset observers when registry changes
            if vm.registryEntry != registryEntry {
                endObservingChanges(for: vm)
                beginObservingChanges(for: vm)
            }
        })
        observers.insert(vm.$state.sink { state in
            Task {
                let isTakeoverAllowed = self.vmWindows[vm] is VMRemoteSessionState && (state == .started || state == .paused)
                await self.remoteServer.broadcast { remote in
                    try await remote.virtualMachine(id: vm.id, didTransitionToState: state, isTakeoverAllowed: isTakeoverAllowed)
                }
            }
        })
        if let registryEntry = registryEntry {
            observers.insert(registryEntry.externalDrivePublisher.sink { drives in
                let mountedDrives = drives.mapValues({ $0.path })
                Task {
                    await self.remoteServer.broadcast { remote in
                        try await remote.mountedDrivesHasChanged(id: vm.id, mountedDrives: mountedDrives)
                    }
                }
            })
        }
        remoteChangeListeners[vm] = observers
        #endif
    }

    private func endObservingChanges(for vm: VMData) {
        #if WITH_SERVER
        remoteChangeListeners.removeValue(forKey: vm)
        #endif
    }

    /// Keys what is kept for a virtual machine again after it moved: its hash takes in its path, so a lookup by it
    /// misses what was put under the old one.
    private func rekey(movedVM vm: VMData) {
        #if os(macOS)
        if let index = vmWindows.firstIndex(where: { $0.key === vm }) {
            let window = vmWindows.remove(at: index).value
            if vmWindows[vm] == nil {
                vmWindows[vm] = window
            }
        }
        #endif
        #if WITH_SERVER
        if let index = remoteChangeListeners.firstIndex(where: { $0.key === vm }) {
            let listeners = remoteChangeListeners.remove(at: index).value
            // one taken off the list, as when its save failed, has nothing more to tell clients
            if remoteChangeListeners[vm] == nil, virtualMachines.contains(where: { $0 === vm }) {
                remoteChangeListeners[vm] = listeners
            }
        }
        #endif
    }

    // MARK: - Other utility functions
    
    /// In some regions, iOS will prompt the user for network access
    func triggeriOSNetworkAccessPrompt() {
        let task = URLSession.shared.dataTask(with: URL(string: "http://captive.apple.com")!)
        task.resume()
    }
    
    /// Execute a task with spinning progress indicator
    /// - Parameter work: Function to execute
    func busyWork(_ work: @escaping () throws -> Void) {
        busyQueue.async {
            DispatchQueue.main.async {
                self.busy = true
            }
            defer {
                DispatchQueue.main.async {
                    self.busy = false
                }
            }
            do {
                try work()
            } catch {
                logger.error("\(error)")
                DispatchQueue.main.async {
                    self.alertItem = .message(error.localizedDescription)
                }
            }
        }
    }
    
    /// Execute a task with spinning progress indicator (Swift concurrency version)
    /// - Parameter work: Function to execute
    @discardableResult
    func busyWorkAsync<T>(_ work: @escaping @Sendable () async throws -> T) -> Task<T, any Error> {
        Task.detached(priority: .userInitiated) {
            await self.setBusyIndicator(true)
            do {
                let result = try await work()
                await self.setBusyIndicator(false)
                return result
            } catch {
                logger.error("\(error)")
                await self.showErrorAlert(message: error.localizedDescription)
                await self.setBusyIndicator(false)
                throw error
            }
        }
    }

    // MARK: - AltKit
    
#if canImport(AltKit) && WITH_JIT
    /// Detect if we are installed from AltStore and can use AltJIT
    var isAltServerCompatible: Bool {
        guard let _ = Bundle.main.infoDictionary?["ALTServerID"] else {
            return false
        }
        guard let _ = Bundle.main.infoDictionary?["ALTDeviceID"] else {
            return false
        }
        return true
    }
    
    /// Find and run AltJIT to enable JIT
    func startAltJIT() throws {
        let event = DispatchSemaphore(value: 0)
        var connectError: Error?
        DispatchQueue.main.async {
            ServerManager.shared.autoconnect { result in
                switch result
                {
                case .failure(let error):
                    logger.error("Could not auto-connect to server. \(error.localizedDescription)")
                    connectError = error
                    event.signal()
                case .success(let connection):
                    connection.enableUnsignedCodeExecution { result in
                        switch result
                        {
                        case .failure(let error):
                            logger.error("Could not enable JIT compilation. \(error.localizedDescription)")
                            connectError = error
                        case .success:
                            logger.debug("Successfully enabled JIT compilation!")
                            Main.jitAvailable = true
                        }
                        
                        connection.disconnect()
                        event.signal()
                    }
                }
            }
            ServerManager.shared.startDiscovering()
        }
        defer {
            ServerManager.shared.stopDiscovering()
        }
        if event.wait(timeout: .now() + 10) == .timedOut {
            throw UTMDataError.altServerNotFound
        } else if let error = connectError {
            throw UTMDataError.altJitError(error.localizedDescription)
        }
    }
#endif

    // MARK - JitStreamer

#if os(iOS) || os(visionOS)
    func jitStreamerAttach() async throws {
        let urlString = String(
            format: "http://%@/attach/%ld/",
            UserDefaults.standard.string(forKey: "JitStreamerAddress") ?? "",
            getpid()
        )
        if let url = URL(string: urlString) {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = "".data(using: .utf8)
            var attachError: Error?
            do {
                let (data, _) = try await URLSession.shared.data(for: request)
                let attachResponse = try JSONDecoder().decode(AttachResponse.self, from: data)
                if !attachResponse.success {
                    attachError = String.localizedStringWithFormat(NSLocalizedString("Failed to attach to JitStreamer:\n%@", comment: "ContentView"), attachResponse.message)
                } else {
                    Main.jitAvailable = true
                }
            } catch is DecodingError {
                throw UTMDataError.jitStreamerDecodeFailed
            } catch {
                throw UTMDataError.jitStreamerAttachFailed
            }
            if let attachError = attachError {
                throw attachError
            }
        } else {
            throw UTMDataError.jitStreamerUrlInvalid(urlString)
        }
    }

    private struct AttachResponse: Decodable {
        var message: String
        var success: Bool
    }
#endif
}

// MARK: - Errors
enum UTMDataError: Error {
    case virtualMachineAlreadyExists
    case virtualMachineUnavailable
    case unsupportedBackend
    case cloneFailed
    case shortcutCreationFailed
    case importFailed
    case importParseFailed
    case altServerNotFound
    case altJitError(String)
    case jitStreamerDecodeFailed
    case jitStreamerAttachFailed
    case jitStreamerUrlInvalid(String)
    case notImplemented
    case reconnectFailed
    case driveHasSnapshots
}

extension UTMDataError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .virtualMachineAlreadyExists:
            return NSLocalizedString("An existing virtual machine already exists with this name.", comment: "UTMData")
        case .virtualMachineUnavailable:
            return NSLocalizedString("This virtual machine is currently unavailable, make sure it is not open in another session.", comment: "UTMData")
        case .unsupportedBackend:
            return NSLocalizedString("Operation not supported by the backend.", comment: "UTMData")
        case .cloneFailed:
            return NSLocalizedString("Failed to clone VM.", comment: "UTMData")
        case .shortcutCreationFailed:
            return NSLocalizedString("Unable to add a shortcut to the new location.", comment: "UTMData")
        case .importFailed:
            return NSLocalizedString("Cannot import this VM. Either the configuration is invalid, created in a newer version of UTM, or on a platform that is incompatible with this version of UTM.", comment: "UTMData")
        case .importParseFailed:
            return NSLocalizedString("Failed to parse imported VM.", comment: "UTMData")
        case .altServerNotFound:
            return NSLocalizedString("Cannot find AltServer for JIT enable. You cannot run VMs until JIT is enabled.", comment: "UTMData")
        case .altJitError(let message):
            return String.localizedStringWithFormat(NSLocalizedString("AltJIT error: %@", comment: "UTMData"), message)
        case .jitStreamerDecodeFailed:
            return NSLocalizedString("Failed to decode JitStreamer response.", comment: "UTMData")
        case .jitStreamerAttachFailed:
            return NSLocalizedString("Failed to attach to JitStreamer.", comment: "UTMData")
        case .jitStreamerUrlInvalid(let urlString):
            return String.localizedStringWithFormat(NSLocalizedString("Invalid JitStreamer attach URL:\n%@", comment: "UTMData"), urlString)
        case .notImplemented:
            return NSLocalizedString("This functionality is not yet implemented.", comment: "UTMData")
        case .reconnectFailed:
            return NSLocalizedString("Failed to reconnect to the server.", comment: "UTMData")
        case .driveHasSnapshots:
            return NSLocalizedString("Space cannot be reclaimed from a drive while it holds snapshots or a suspended state.", comment: "UTMData")
        }
    }
}

// MARK: - Remote Client

/// Declare host capabilities to any remote client
struct UTMCapabilities: OptionSet, Codable {
    let rawValue: UInt

    /// If set, no trick is needed to get JIT working as the process is entitled.
    static let hasJitEntitlements = Self(rawValue: 1 << 0)

    /// If set, virtualization is supported by this host.
    static let hasHypervisorSupport = Self(rawValue: 1 << 1)
    
    /// If set, host is aarch64
    static let isAarch64 = Self(rawValue: 1 << 2)
    
    /// If set, host is x86_64
    static let isX86_64 = Self(rawValue: 1 << 3)

    /// If set, QEMU can create vmnet (shared, host-only and bridged) networks.
    static let hasVmnetEntitlement = Self(rawValue: 1 << 4)

    /// If set, a display's keys can be sent several at once (`SendDisplayKeys`), as a UTM Server on a Mac does.
    static let hasDisplayKeySequences = Self(rawValue: 1 << 5)
    static let hasFlClashControls = Self(rawValue: 1 << 6)

    static internal(set) var current: Self = {
        var current = Self()
        #if WITH_JIT
        if jb_has_jit_entitlement() {
            current.insert(.hasJitEntitlements)
        }
        if jb_has_hypervisor() {
            current.insert(.hasHypervisorSupport)
        }
        #endif
        #if os(macOS)
        if jb_has_vmnet_entitlement() {
            current.insert(.hasVmnetEntitlement)
        }
        current.insert(.hasDisplayKeySequences)
        current.insert(.hasFlClashControls)
        #endif
        #if arch(arm64)
        current.insert(.isAarch64)
        #endif
        #if arch(x86_64)
        current.insert(.isX86_64)
        #endif
        return current
    }()
}

#if WITH_REMOTE || os(macOS)
/// How long one attempt to connect to the Mac again may take: a Mac that also has a relay is tried directly first, for
/// up to 5 seconds, and the relay handshake itself may take up to 20 seconds on a slow cellular link.
private let kReconnectTimeoutSeconds: UInt64 = 30
/// How long the Mac has to list its virtual machines on a connection made again.
private let kReconnectListTimeoutSeconds: Double = 30
/// How many times the Mac is tried, a while apart, before the connection is given up: after this device sleeps, its
/// network takes a while to come back.
private let kReconnectAttempts = 8
/// How often the Mac is asked whether it still answers, and how long it has to.
private let kHeartbeatIntervalSeconds: Double = 10
private let kHeartbeatTimeoutSeconds: Double = 10
/// How long an open display may go without a frame: the Mac sends one at least every second while the virtual machine
/// runs, though a large keyframe over a slow link may take longer while inbound bytes are still arriving.
private let kDisplayStallSeconds: Double = 8
private let kDisplayReceivingStallSeconds: Double = 20
/// How long the Mac has to answer when an Apple virtual machine's display opens again.
private let kDisplayReopenTimeoutSeconds: Double = 8

@MainActor
class UTMRemoteData: UTMData {
    /// What the list waits for from the Mac, for a note that says so.
    enum RemoteActivity {
        case loadingList
        case reconnecting
    }

    /// Remote access client
    private(set) var remoteClient: UTMRemoteClient!

    #if !os(macOS)
    /// The Apple virtual machine display that is open, shown in place of everything else: presented
    /// from its controls, which a popover holds, it closed whenever the popover did, as on rotation.
    @Published var appleDisplay: UTMRemoteAppleDisplay?
    #endif

    /// What the list waits for from the Mac, while it does.
    @Published private(set) var remoteActivity: RemoteActivity?

    #if os(macOS)
    /// Name of the Mac connected to, shown with its virtual machines.
    @Published var serverName: String = ""
    #endif

    /// The reconnect under way. The connection's failure and a display the Mac does not answer can
    /// both ask for one, and they share it.
    private var reconnectTask: Task<UTMRemoteClient.Remote, any Error>?

    /// The pause before the next attempt of the reconnect under way, which a forced reconnect cuts short.
    private var reconnectDelay: Task<Void, Never>?

    /// Checks the connection while there is one.
    private var watchTask: Task<Void, Never>?
    private var connectionObserver: AnyCancellable?
    /// Set when this device wakes, or the app is back from the background, for the connection and the displays to be
    /// checked at once.
    private var isWakeCheckDue = false
    /// Whether the app went to the background since it was last active: a display's decoder stops there.
    private var hasBeenInBackground = false
    /// Set when the app returns to the foreground while `reconnectTask` is still finishing (for example during
    /// `listRefreshFromRemote()` after `reopenAppleDisplays` already ran in the background).
    private var isForegroundResumeDeferred = false
    private var appliedListConnectionID: ObjectIdentifier?
    private var appliedListWireSequence: UInt64 = 0
    private var nextLocalListRevision: UInt64 = 0
    private var appliedLocalListRevision: UInt64 = 0

    #if os(macOS)
    private var wakeObserver: NSObjectProtocol?
    #else
    private var lifecycleObservers: [NSObjectProtocol] = []
    #endif

    override var isRemoteList: Bool {
        true
    }

    /// The Apple virtual machine displays that are open, which come back on a new connection.
    #if DEBUG
    var appleDisplaysOverrideForTesting: [UTMRemoteAppleDisplay]?
    #endif
    private var appleDisplays: [UTMRemoteAppleDisplay] {
        #if DEBUG
        if let override = appleDisplaysOverrideForTesting {
            return override
        }
        #endif
        #if os(macOS)
        return vmWindows.values.compactMap { ($0 as? VMDisplayRemoteWindowController)?.remoteDisplay }
        #else
        return appleDisplay.map { [$0] } ?? []
        #endif
    }

    #if DEBUG
    func seedVirtualMachinesForTesting(_ vms: [VMData]) {
        listReplace(with: vms)
    }
    #endif

    override init() {
        super.init()
        self.remoteClient = UTMRemoteClient(data: self)
        watchConnections()
        #if !os(macOS)
        observeLifecycle()
        #endif
    }

    override func listLoadFromDefaults() {
        // do nothing since we do not load from VMList
    }

    override func listRefresh() async {
        let task = busyWorkAsync {
            try await self.listRefreshFromRemote()
        }
        remoteActivity = .loadingList
        Task {
            _ = try? await task.value
            if remoteActivity == .loadingList {
                remoteActivity = nil
            }
        }
    }

    /// Connects to the Mac again, one attempt at a time: a call while one is under way waits for it.
    /// An Apple virtual machine's display that is open comes back on the new connection first, as it
    /// is what is on screen. The Mac is tried a few times, a while apart, before this gives up.
    /// - Parameter isForced: Tries again at once, when the reconnect under way waits for its next attempt.
    func reconnect(to server: UTMRemoteClient.State.SavedServer, isForced: Bool = false) async throws {
        if let reconnectTask = reconnectTask {
            if isForced {
                reconnectDelay?.cancel()
            }
            _ = try await reconnectTask.value
            return
        }
        let task: Task<UTMRemoteClient.Remote, any Error> = busyWorkAsync { [self] in
            var attempt = 1
            while true {
                do {
                    return try await reconnectOnce(to: server)
                } catch {
                    guard attempt < kReconnectAttempts, !Task.isCancelled, !UTMRemoteData.isRefusal(error) else {
                        throw error
                    }
                    logger.debug("Connecting to UTM Server again failed (attempt \(attempt)): \(error.localizedDescription)")
                    await pauseBeforeReconnecting(seconds: UInt64(min(15, 1 << (attempt - 1))))
                    guard !Task.isCancelled else {
                        throw UTMDataError.reconnectFailed
                    }
                    attempt += 1
                    // the displays keep saying so, rather than that their pictures did not come back
                    await beginAppleDisplaysRecovery(.reconnecting)
                }
            }
        }
        reconnectTask = task
        remoteActivity = .reconnecting
        #if os(macOS)
        // the windows say so until their pictures come back
        beginAppleDisplaysRecovery(.reconnecting)
        #else
        if !hasBeenInBackground && UIApplication.shared.applicationState == .active {
            // the connection failed while in use: the decoder still shows the last picture
            appleDisplay?.keepPicture()
        }
        appleDisplay?.beginRecovery(.reconnecting)
        #endif
        defer {
            if reconnectTask == task {
                reconnectTask = nil
                if remoteActivity == .reconnecting {
                    remoteActivity = nil
                }
            }
        }
        #if !os(macOS)
        // make all active sessions wait on the reconnect
        for session in VMSessionState.allActiveSessions.values {
            let vm = session.vm as! UTMRemoteSpiceVirtualMachine
            Task {
                do {
                    try await vm.reconnectServer {
                        try await task.value
                    }
                } catch {
                    session.stop()
                }
            }
        }
        #endif
        let remote = try await task.value
        if reconnectTask == task {
            reconnectTask = nil
            if remoteActivity == .reconnecting {
                remoteActivity = nil
            }
        }
        await completeDeferredForegroundResumeIfNeeded(on: remote)
    }

    /// One attempt to connect to the Mac again. The displays that are open come back on the new connection, and the
    /// list with them; a connection that the Mac does not list its virtual machines on in time is closed.
    private func reconnectOnce(to server: UTMRemoteClient.State.SavedServer) async throws -> UTMRemoteClient.Remote {
        let connecting = Task {
            try await remoteClient.connect(server)
        }
        let timeoutTask = Task {
            try await Task.sleep(nanoseconds: kReconnectTimeoutSeconds * NSEC_PER_SEC)
            connecting.cancel()
        }
        defer {
            timeoutTask.cancel()
        }
        do {
            try await withTaskCancellationHandler {
                try await connecting.value
            } onCancel: {
                connecting.cancel()
            }
        } catch is CancellationError {
            throw UTMDataError.reconnectFailed
        }
        guard let remote = await remoteClient.server else {
            throw UTMDataError.reconnectFailed
        }
        await reopenAppleDisplays(on: remote)
        do {
            try await UTMRemoteClient.withDeadline(kReconnectListTimeoutSeconds) {
                try await self.listRefreshFromRemote()
            }
        } catch {
            remote.close()
            throw error
        }
        return remote
    }

    /// Whether the Mac refused the connection itself, which trying again would not change.
    nonisolated private static func isRefusal(_ error: Error) -> Bool {
        switch error {
        case UTMRemoteClient.ConnectionError.passwordRequired,
             UTMRemoteClient.ConnectionError.passwordInvalid,
             UTMRemoteClient.ConnectionError.fingerprintMismatch,
             UTMRemoteClient.ConnectionError.fingerprintUntrusted,
             UTMRemoteClient.ClientError.versionMismatch:
            return true
        default:
            return false
        }
    }

    /// Waits before the next attempt to connect again, unless a forced reconnect cuts the pause short.
    private func pauseBeforeReconnecting(seconds: UInt64) async {
        let delay = Task {
            _ = try? await Task.sleep(nanoseconds: seconds * NSEC_PER_SEC)
        }
        reconnectDelay = delay
        await withTaskCancellationHandler {
            await delay.value
        } onCancel: {
            delay.cancel()
        }
        if reconnectDelay == delay {
            reconnectDelay = nil
        }
    }

    /// Says on the displays that are open that their pictures are coming back.
    private func beginAppleDisplaysRecovery(_ recovery: UTMRemoteAppleDisplay.Recovery) {
        for display in appleDisplays {
            display.beginRecovery(recovery)
        }
    }

    /// Leaves the Mac for the list of servers, to pick another. A reconnect under way stops; the
    /// virtual machines keep running on the Mac.
    @discardableResult
    func disconnect() -> Task<Void, Never> {
        Task {
            // first, so that no reconnect starts after this
            await remoteClient.disconnect()
            reconnectTask?.cancel()
            reconnectTask = nil
            remoteActivity = nil
            #if os(macOS)
            // their windows only stop showing them
            for vm in virtualMachines {
                close(vm: vm)
            }
            #else
            for session in VMSessionState.allActiveSessions.values {
                session.stop()
            }
            #endif
            // the list is this Mac's: another Mac's comes once connected to it
            listReplace(with: [])
        }
    }

    #if os(macOS)
    /// The connection failed and could not be made again: the windows of the Mac's virtual machines close, as they
    /// can no longer show them, the list empties, and the main window shows the error.
    func connectionDidFail(_ error: Error) {
        reconnectTask?.cancel()
        reconnectTask = nil
        remoteActivity = nil
        for vm in virtualMachines {
            close(vm: vm)
        }
        listReplace(with: [])
        alertItem = .message(error.localizedDescription)
    }
    #endif

    /// Checks the connection to the Mac while there is one. Its other end can go away without a word, as when this
    /// device sleeps, more so through a proxy: the requests on it then wait for good, and the displays stay black.
    private func watchConnections() {
        connectionObserver = remoteClient.state.$isConnected.removeDuplicates().sink { [weak self] isConnected in
            guard let self = self else {
                return
            }
            self.watchTask?.cancel()
            self.watchTask = isConnected ? Task { [weak self] in
                await self?.watchConnection()
            } : nil
        }
        #if os(macOS)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isWakeCheckDue = true
            }
        }
        #endif
    }

    /// Asks the Mac every few seconds whether it still answers, while the app is in use, and opens again the displays
    /// whose frames stopped. Just after this device wakes, it asks at once, and opens again the displays whose pictures
    /// are not on their way back already.
    private func watchConnection() async {
        var lastAnswer = Date()
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2 * NSEC_PER_SEC)
            // a reconnect under way opens the displays again itself
            guard !Task.isCancelled, isInUse, reconnectTask == nil, let server = await remoteClient.server, !server.isClosed else {
                continue
            }
            let isAfterWake = isWakeCheckDue
            isWakeCheckDue = false
            let displays = stalledAppleDisplays(afterWake: isAfterWake)
            let isDisplayStalled = isAfterWake || !displays.isEmpty
            guard isDisplayStalled || Date().timeIntervalSince(lastAnswer) >= kHeartbeatIntervalSeconds else {
                continue
            }
            if await check(server, timeout: isDisplayStalled ? kDisplayReopenTimeoutSeconds : kHeartbeatTimeoutSeconds, reopening: displays) {
                lastAnswer = Date()
            }
        }
    }

    /// Whether the app is in use: in the background, UTM Remote does not ask the Mac.
    private var isInUse: Bool {
        #if os(macOS)
        true
        #else
        UIApplication.shared.applicationState == .active
        #endif
    }

    /// The displays open on virtual machines that run, whose frames stopped coming, or all of them just after this device
    /// woke. A picture on its way back is left to come; one that did not come in time is asked for again, and a slow link
    /// still delivering inbound bytes gets extra headroom to finish a large keyframe.
    private func stalledAppleDisplays(afterWake: Bool) -> [UTMRemoteAppleDisplay] {
        appleDisplays.filter { display in
            guard display.isOpen, isRunning(display.id) else {
                return false
            }
            let isComingBack = display.recovery != nil && display.recovery != .stalled
            guard !isComingBack else {
                return false
            }
            if afterWake {
                return true
            }
            let stallLimit = display.traffic.secondsSinceLastReceive < 2.5 ? kDisplayReceivingStallSeconds : kDisplayStallSeconds
            return display.secondsSinceLastFrame > stallLimit
        }
    }

    /// Whether the Mac says the virtual machine runs: only then does its display get frames.
    private func isRunning(_ id: UUID) -> Bool {
        (virtualMachines.first(where: { $0.id == id }) as? VMRemoteData)?.remoteState == .started
    }

    /// Whether the Mac answers on `server` in time; `displays` are then opened again on it. A connection the Mac does not
    /// answer on is closed, which ends the requests waiting on it, and made again.
    private func check(_ server: UTMRemoteClient.Remote, timeout: Double, reopening displays: [UTMRemoteAppleDisplay]) async -> Bool {
        for display in displays {
            // the last frame stands in, where the device shows it
            display.keepPicture()
            display.beginRecovery(.resuming)
        }
        do {
            _ = try await UTMRemoteClient.withDeadline(timeout) {
                try await server.listVirtualMachines()
            }
            for display in displays {
                try await display.reopen(on: server, timeout: kDisplayReopenTimeoutSeconds)
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard await remoteClient.server === server, !server.isClosed else {
                // left, or connected again, meanwhile
                return false
            }
            logger.debug("UTM Server stopped answering, connecting again: \(error.localizedDescription)")
            server.close()
            await remoteClient.reconnect()
            return false
        }
    }

    /// Connects to the Mac again for the Apple virtual machine's display, whose picture did not come
    /// back by itself.
    func reconnectAppleDisplay() {
        Task {
            await remoteClient.reconnect(isForced: true)
        }
    }

    private var isSystemInBackground: Bool {
        #if os(macOS)
        false
        #else
        UIApplication.shared.applicationState == .background
        #endif
    }

    /// Opens the displays that are on screen again, on a new connection to the Mac.
    func reopenAppleDisplays(on server: UTMRemoteClient.Remote, displays: [UTMRemoteAppleDisplay]? = nil) async {
        let targetDisplays = displays ?? appleDisplays
        if hasBeenInBackground || isSystemInBackground {
            for display in targetDisplays {
                display.pauseForBackground()
                try? await display.reopen(on: server, timeout: kDisplayReopenTimeoutSeconds)
            }
            return
        }
        isForegroundResumeDeferred = false
        for display in targetDisplays {
            do {
                try await display.reopen(on: server, timeout: kDisplayReopenTimeoutSeconds)
            } catch {
                // a connection just made that does not answer is not likely to soon
                display.stall()
            }
        }
    }

    /// Completes a foreground display resume that arrived while `reconnectTask` was still refreshing the VM list
    /// after `reopenAppleDisplays` had already skipped opening in the background.
    func completeDeferredForegroundResumeIfNeeded(
        on server: UTMRemoteClient.Remote,
        displays: [UTMRemoteAppleDisplay]? = nil,
        isCurrentServer: Bool? = nil
    ) async {
        guard isForegroundResumeDeferred else {
            return
        }
        isForegroundResumeDeferred = false
        let serverStillActive: Bool
        if let isCurrentServer = isCurrentServer {
            serverStillActive = isCurrentServer
        } else if server.isClosed {
            serverStillActive = false
        } else {
            let current = await remoteClient.server
            serverStillActive = (current === server)
        }
        guard !hasBeenInBackground, !isSystemInBackground, serverStillActive else {
            return
        }
        for display in (displays ?? appleDisplays) where display.needsForegroundStreamResume {
            display.beginRecovery(.resuming)
            do {
                try await display.resumeFromBackground(on: server, timeout: kDisplayReopenTimeoutSeconds)
            } catch {
                display.stall()
            }
        }
    }

    func handleDidEnterBackground(displays: [UTMRemoteAppleDisplay]? = nil) {
        hasBeenInBackground = true
        isForegroundResumeDeferred = false
        for display in displays ?? appleDisplays {
            display.pauseForBackground()
        }
    }

    /// Brings the display's picture back when the app is active again after the background, where the
    /// decoder stopped, and the connection may have too. Opening the display again on the same
    /// connection tells which: the Mac answers at once, or the connection is made again.
    func handleDidBecomeActive(
        displays: [UTMRemoteAppleDisplay]? = nil,
        isReconnecting: Bool? = nil,
        currentServer: (() async -> UTMRemoteClient.Remote?)? = nil
    ) {
        let targetDisplays = displays ?? appleDisplays
        guard hasBeenInBackground else {
            // the app was only interrupted, as by Control Center
            for display in targetDisplays {
                display.discardKeptPicture()
            }
            return
        }
        hasBeenInBackground = false
        let openDisplays = targetDisplays.filter(\.isOpen)
        guard !openDisplays.isEmpty else {
            // the connection is checked even when no display is open
            isWakeCheckDue = true
            return
        }
        for display in openDisplays {
            display.prepareForForeground()
        }
        if isReconnecting ?? (reconnectTask != nil) {
            // the reconnect under way opens the display itself, or right after its list refresh finishes
            isForegroundResumeDeferred = true
            for display in openDisplays {
                display.beginRecovery(.reconnecting)
            }
            return
        }
        isForegroundResumeDeferred = false
        for display in openDisplays {
            display.beginRecovery(.resuming)
        }
        let resolveServer = currentServer ?? { [remoteClient] in await remoteClient?.server }
        Task {
            guard let server = await resolveServer() else {
                return
            }
            for display in openDisplays {
                do {
                    try await display.resumeFromBackground(on: server, timeout: kDisplayReopenTimeoutSeconds)
                } catch {
                    // no answer: the connection is gone, unless the display closed or a reconnect replaced
                    // the connection meanwhile
                    if (displays ?? self.appleDisplays).contains(where: { $0 === display }),
                       await resolveServer() === server {
                        server.close()
                        await self.remoteClient?.reconnect()
                    }
                }
            }
        }
    }

    #if !os(macOS)
    /// Follows the app in and out of the foreground for the display. Its picture is kept while still
    /// on screen, as the notification comes before the app leaves the foreground.
    private func observeLifecycle() {
        let center = NotificationCenter.default
        lifecycleObservers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.appleDisplay?.keepPicture()
                }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleDidEnterBackground()
                }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleDidBecomeActive()
                }
            },
        ]
    }
    #endif

    private func beginRemoteListUpdate() -> UInt64 {
        nextLocalListRevision &+= 1
        return nextLocalListRevision
    }

    private func claimRemoteListApplication(
        for server: UTMRemoteClient.Remote,
        currentServer: UTMRemoteClient.Remote?,
        wireSequence: UInt64,
        localRevision: UInt64
    ) -> Bool {
        guard currentServer === server, !server.isClosed else {
            return false
        }
        let connectionID = ObjectIdentifier(server)
        if appliedListConnectionID != connectionID {
            appliedListConnectionID = connectionID
            appliedListWireSequence = wireSequence
            appliedLocalListRevision = localRevision
            return true
        }
        if wireSequence > 0 && appliedListWireSequence > 0 {
            guard wireSequence > appliedListWireSequence else {
                return false
            }
        } else {
            guard localRevision > appliedLocalListRevision else {
                return false
            }
        }
        if wireSequence > appliedListWireSequence {
            appliedListWireSequence = wireSequence
        }
        if localRevision > appliedLocalListRevision {
            appliedLocalListRevision = localRevision
        }
        return true
    }

    private func reconcileRemoteVirtualMachines(
        orderedIDs: [UUID],
        items: [UTMRemoteMessageServer.VirtualMachineInformation],
        server: UTMRemoteClient.Remote,
        reloadExistingOnIOS: Bool
    ) -> [VMData] {
        let existingByID = virtualMachines.reduce(into: [UUID: VMRemoteData]()) { partialResult, vm in
            if let remoteVM = vm as? VMRemoteData {
                partialResult[vm.id] = remoteVM
            }
        }
        let itemsByID = items.reduce(into: [UUID: UTMRemoteMessageServer.VirtualMachineInformation]()) { partialResult, item in
            partialResult[item.id] = item
        }
        #if !os(macOS)
        let openSessionVms = VMSessionState.allActiveSessions.values.map({ $0.vm })
        #endif
        return orderedIDs.compactMap { id -> VMData? in
            guard let item = itemsByID[id] else {
                return nil
            }
            #if os(macOS)
            // a virtual machine keeps its object, and with it its window, across list pushes and reconnects
            if let existing = existingByID[id], existing.backend == item.backend {
                existing.update(fromRemoteItem: item, server: server)
                return existing
            }
            return VMRemoteData(fromRemoteItem: item)
            #else
            if !reloadExistingOnIOS, let existing = existingByID[id], existing.backend == item.backend {
                existing.update(fromRemoteItem: item, server: server)
                return existing
            }
            let wrapped = openSessionVms.first(where: { $0.id == item.id }) as? UTMRemoteSpiceVirtualMachine
            return VMRemoteData(fromRemoteItem: item, existingWrapped: wrapped)
            #endif
        }
    }

    private func listRefreshFromRemote() async throws {
        let localRevision = beginRemoteListUpdate()
        guard let server = await remoteClient.server else {
            throw UTMRemoteClient.ClientError.connectionClosed
        }
        #if !os(macOS)
        if let capabilities = server.capabilities {
            UTMCapabilities.current = capabilities
        }
        #endif
        let snapshot = try await server.listVirtualMachinesSnapshot()
        let items = try await server.getVirtualMachineInformation(for: snapshot.ids)
        let currentServer = await remoteClient.server
        guard claimRemoteListApplication(
            for: server,
            currentServer: currentServer,
            wireSequence: snapshot.sequence,
            localRevision: localRevision
        ) else {
            return
        }
        let vms = reconcileRemoteVirtualMachines(
            orderedIDs: snapshot.ids,
            items: items,
            server: server,
            reloadExistingOnIOS: true
        )
        await loadVirtualMachines(vms, server: server, localRevision: localRevision, wireSequence: snapshot.sequence)
    }

    private func loadVirtualMachines(
        _ vms: [VMData],
        server: UTMRemoteClient.Remote,
        localRevision: UInt64,
        wireSequence: UInt64
    ) async {
        listReplace(with: vms)
        let connectionID = ObjectIdentifier(server)
        for vm in vms {
            guard !server.isClosed,
                  appliedListConnectionID == connectionID,
                  (wireSequence > 0 ? appliedListWireSequence == wireSequence : appliedLocalListRevision == localRevision) else {
                break
            }
            let remoteVM = vm as! VMRemoteData
            if remoteVM.isLoaded {
                continue
            }
            do {
                try await remoteVM.load(withRemoteServer: server)
            } catch {
                remoteVM.unavailableReason = error.localizedDescription
            }
            await Task.yield()
        }
    }

    func remoteListHasChanged(
        ids: [UUID],
        from sourceServer: UTMRemoteClient.Remote? = nil,
        wireSequence: UInt64 = 0
    ) async {
        let localRevision = beginRemoteListUpdate()
        let activeServer = await remoteClient.server
        if let sourceServer = sourceServer, sourceServer !== activeServer {
            return
        }
        guard let server = sourceServer ?? activeServer, !server.isClosed else {
            return
        }
        var fetchedItems: [UTMRemoteMessageServer.VirtualMachineInformation] = []
        if !ids.isEmpty {
            guard let items = try? await server.getVirtualMachineInformation(for: ids) else {
                return
            }
            fetchedItems = items
        }
        let currentServer = await remoteClient.server
        guard claimRemoteListApplication(
            for: server,
            currentServer: currentServer,
            wireSequence: wireSequence,
            localRevision: localRevision
        ) else {
            return
        }
        let vms = reconcileRemoteVirtualMachines(
            orderedIDs: ids,
            items: fetchedItems,
            server: server,
            reloadExistingOnIOS: false
        )
        await loadVirtualMachines(vms, server: server, localRevision: localRevision, wireSequence: wireSequence)
    }

    func remoteQemuConfigurationHasChanged(id: UUID, configuration: UTMQemuConfiguration) async {
        #if !os(macOS) // a QEMU virtual machine is not loaded on a Mac
        guard let vm = virtualMachines.first(where: { $0.id == id }) as? VMRemoteData else {
            return
        }
        await vm.reloadConfiguration(withRemoteServer: remoteClient.server, config: configuration)
        #endif
    }

    func remoteMountedDrivesHasChanged(id: UUID, mountedDrives: [String: String]) async {
        guard let vm = virtualMachines.first(where: { $0.id == id }) as? VMRemoteData else {
            return
        }
        vm.updateMountedDrives(mountedDrives)
    }

    func remoteVirtualMachineDidTransition(id: UUID, state: UTMVirtualMachineState, isTakeoverAllowed: Bool) async {
        guard let vm = virtualMachines.first(where: { $0.id == id }) else {
            return
        }
        let remoteVM = vm as! VMRemoteData
        remoteVM.isTakeoverAllowed = isTakeoverAllowed
        remoteVM.remoteState = state
        #if os(macOS)
        if let wrapped = remoteVM.wrapped as? any UTMRemoteVirtualMachine {
            await wrapped.updateRemoteState(state)
        }
        #else
        // a VM that is not loaded here, such as an Apple VM, has no SPICE virtual machine to update
        if let wrapped = remoteVM.wrapped as? UTMRemoteSpiceVirtualMachine {
            await wrapped.updateRemoteState(state)
        }
        #endif
    }

    func remoteVirtualMachineDidError(id: UUID, message: String) async {
        #if os(macOS)
        // the window of the virtual machine says so, as it does for one that runs here
        if let wrapped = virtualMachines.first(where: { $0.id == id })?.wrapped, let delegate = wrapped.delegate {
            delegate.virtualMachine(wrapped, didErrorWithMessage: message)
        } else {
            alertItem = .message(message)
        }
        #else
        if let session = VMSessionState.allActiveSessions.values.first(where: { $0.vm.id == id }) {
            session.nonfatalError = message
        }
        #endif
    }

    override func listMove(fromOffsets: IndexSet, toOffset: Int) {
        let ids = fromOffsets.map({ virtualMachines[$0].id })
        Task {
            try await remoteClient.server.reorderVirtualMachines(fromIds: ids, toOffset: toOffset)
        }
        super.listMove(fromOffsets: fromOffsets, toOffset: toOffset)
    }

    override func save(vm: VMData) async throws {
        throw UTMDataError.notImplemented
    }

    override func discardChanges(for vm: VMData) throws {
        throw UTMDataError.notImplemented
    }

    override func create<Config: UTMConfiguration>(config: Config) async throws -> VMData {
        throw UTMDataError.notImplemented
    }

    @discardableResult
    override func delete(vm: VMData, alsoRegistry: Bool) async throws -> Int? {
        throw UTMDataError.notImplemented
    }

    @discardableResult
    override func clone(vm: VMData) async throws -> VMData {
        throw UTMDataError.notImplemented
    }

    override func export(vm: VMData, to url: URL) async throws {
        throw UTMDataError.notImplemented
    }

    override func move(vm: VMData, to url: URL) async throws {
        throw UTMDataError.notImplemented
    }

    override func template(vm: VMData) async throws {
        throw UTMDataError.notImplemented
    }

    override func computeSize(for vm: VMData) async -> Int64 {
        (try? await remoteClient.server.getPackageSize(for: vm.id)) ?? 0
    }

    override func importUTM(from url: URL, asShortcut: Bool) async throws {
        throw UTMDataError.notImplemented
    }

    override func mountSupportTools(for vm: any UTMVirtualMachine) async throws {
        try await remoteClient.server.mountGuestToolsOnVirtualMachine(id: vm.id)
    }
}
#endif
