import Common
import FileProvider
import SwiftData
import TestKit
import Testing
import UniformTypeIdentifiers

@testable import ExtensionKit

extension TestSandbox {
    fileprivate func getExtensionAndClient() async throws -> (
        Extension, CoreClient
    ) {
        let client = try await client
        let ext = Extension(client: client) { id in
            var names: [String] = []
            var id = id
            while id != .rootContainer {
                let item = try await client.item(for: id)
                names.insert(item.name, at: 0)
                guard let parent = item.parentId else {
                    throw CoreError.itemNotFound
                }
                id = parent
            }
            return self.url(for: names.joined(separator: "/"), in: .local)
        }
        return (ext, client)
    }

    @discardableResult
    fileprivate func create(
        file filename: String,
        in parentId: NSFileProviderItemIdentifier,
        with ext: Extension
    ) async throws -> NSFileProviderItem {
        let contents = try createFile(
            at: UUID().uuidString,
            in: .group,
            contents: filename
        )
        let (item, _, _) = try await ext.createItem(
            basedOn: ItemTemplate(
                parentItemIdentifier: parentId,
                filename: filename,
                contentType: .text,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: .rw,
                documentSize: NSNumber(value: filename.utf8.count)
            ),
            fields: [
                .contents, .filename, .parentItemIdentifier, .fileSystemFlags,
                .typeAndCreator,
            ],
            contents: contents,
            options: [],
            request: NSFileProviderRequest(),
            progress: Progress()
        )
        return item
    }

    fileprivate func move(
        _ itemId: NSFileProviderItemIdentifier,
        to parentId: NSFileProviderItemIdentifier,
        name: String,
        with ext: Extension
    ) async throws {
        _ = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: itemId,
                parentItemIdentifier: parentId,
                filename: name,
                contentType: .text
            ),
            baseVersion: NSFileProviderItemVersion(),
            changedFields: [.filename, .parentItemIdentifier],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: Progress()
        )
    }

    fileprivate func delete(
        _ itemId: NSFileProviderItemIdentifier,
        basedOn version: NSFileProviderItemVersion,
        with ext: Extension
    ) async throws {
        try await ext.deleteItem(
            identifier: itemId,
            baseVersion: version,
            request: NSFileProviderRequest(),
            progress: Progress()
        )
    }

    fileprivate func version(
        of itemId: NSFileProviderItemIdentifier,
        with ext: Extension
    ) async throws -> NSFileProviderItemVersion {
        let item = try await ext.item(
            for: itemId,
            request: NSFileProviderRequest(),
            progress: Progress()
        )
        return try #require(item.itemVersion)
    }
}

struct ExtensionTests {
    @Test(arguments: [
        CoreError.serviceUnreachable,
        CoreError.remotePathNotFound,
    ])
    func mapsToFileProviderServerUnreachable(error: CoreError) {
        let nsError = error.asNSError as NSError
        #expect(nsError.domain == NSFileProviderErrorDomain)
        #expect(nsError.code == NSFileProviderError.serverUnreachable.rawValue)
    }

    @Test(arguments: [
        CoreError.profileNotFound,
        CoreError.notAuthenticated,
    ])
    func mapsToFileProviderNotAuthenticated(error: CoreError) {
        let nsError = error.asNSError as NSError
        #expect(nsError.domain == NSFileProviderErrorDomain)
        #expect(nsError.code == NSFileProviderError.notAuthenticated.rawValue)
    }

    @Test func readSmallFileSucceeds() async throws {
        // cat small-file.txt
        let sandbox = TestSandbox()
        let contents = "Hello, World!"
        try sandbox.createFile(at: "small-file.txt", contents: contents)
        let (ext, client) = try await sandbox.getExtensionAndClient()

        // Fetch FPItemID(<id>)
        let readProgress = Progress()
        let (url, item) = try await ext.fetchContents(
            for: client.child(name: "small-file.txt"),
            version: nil,
            request: NSFileProviderRequest(),
            progress: readProgress
        )

        let type = try #require(item.contentType)
        #expect(item.filename == "small-file.txt")
        #expect(type.conforms(to: .text))
        #expect(item.documentSize??.intValue == contents.count)
        #expect(item.fileSystemFlags == .rw)
        #expect(try String(contentsOf: url, encoding: .utf8) == contents)
        #expect(readProgress.isFinished)
    }

    @Test func readLargeFileSucceeds() async throws {
        // cat large-file.dat
        let sandbox = TestSandbox()
        let data = Data(count: 10_485_760)
        try sandbox.createFile(at: "large-file.dat", data: data)
        let (ext, client) = try await sandbox.getExtensionAndClient()

        // Fetch FPItemID(<id>)
        let readProgress = Progress()
        let (url, item) = try await ext.fetchContents(
            for: client.child(name: "large-file.dat"),
            version: nil,
            request: NSFileProviderRequest(),
            progress: readProgress
        )

        #expect(item.filename == "large-file.dat")
        #expect(item.documentSize??.intValue == data.count)
        #expect(try Data(contentsOf: url) == data)
        #expect(readProgress.isFinished)
    }

    @Test func readPartialFileSucceeds() async throws {
        // dd if=partial-file.dat bs=1m skip=5 count=1
        let sandbox = TestSandbox()
        let data = (0..<1024).reduce(into: Data()) { data, i in
            data.append(contentsOf: repeatElement(UInt8(i % 256), count: 1024))
        }
        try sandbox.createFile(at: "partial-file.dat", data: data)
        let (ext, client) = try await sandbox.getExtensionAndClient()

        // Read FPItemID(<id>) with range Optional({10240, 10240})
        let requestedRange = NSRange(location: 10 * 1024, length: 10 * 1024)
        let readProgress = Progress()
        let (url, item, returnedRange) = try await ext.fetchPartialContents(
            for: client.child(name: "partial-file.dat"),
            version: NSFileProviderItemVersion(),
            request: NSFileProviderRequest(),
            minimalRange: requestedRange,
            aligningTo: 16384,
            progress: readProgress
        )

        let chunkSize = 256 * 1024  // FileChunk.size
        #expect(item.filename == "partial-file.dat")
        #expect(item.documentSize??.intValue == data.count)
        #expect(returnedRange == NSRange(0..<chunkSize))

        let handle = try FileHandle(forReadingFrom: url)
        try handle.seek(toOffset: UInt64(requestedRange.location))
        let actual = try handle.read(upToCount: requestedRange.length)

        let expected = (10..<20).reduce(into: Data()) { data, i in
            data.append(contentsOf: repeatElement(UInt8(i % 256), count: 1024))
        }

        #expect(actual == expected)
        #expect(readProgress.isFinished)
    }

    @Test func readFileWithCancellation() async throws {
        let sandbox = TestSandbox()
        let data = Data(count: 50_485_760)
        try sandbox.createFile(at: "cancellable.dat", data: data)
        let (ext, client) = try await sandbox.getExtensionAndClient()

        let progress = Progress()
        let fetchTask = Task {
            try await ext.fetchContents(
                for: client.child(name: "cancellable.dat"),
                version: nil,
                request: NSFileProviderRequest(),
                progress: progress
            )
        }
        progress.cancel()

        await #expect(throws: CoreError.userCancelled) {
            try await fetchTask.value
        }
    }

    @Test func readPackageSucceeds() async throws {
        // open Document.rtfd
        let date = Date(timeIntervalSince1970: 1_767_225_600)

        let sandbox = TestSandbox()
        let contents = "{\rtf1 hello}"
        try sandbox.createFile(
            at: "Document.rtfd/TXT.rtf",
            contents: contents,
            modifyDate: date
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()

        // Fetch contents of FPItemID(<id>), request: FPRequest()
        let progress = Progress()
        let (url, item) = try await ext.fetchContents(
            for: client.child(name: "Document.rtfd"),
            version: nil,
            request: NSFileProviderRequest(),
            progress: progress
        )

        // FPItem(id: FPItemID(<id>), parentId: .rootContainer, filename: Document.rtfd, contentType: com.apple.rtfd, capabilities: FPItemCapabilities(rawValue: 63, reading, writing, reparenting, renaming, trashing, deleting), fileSystemFlags: FPFileSystemFlags(rawValue: 7, executable, readable, writable), createTime: 2026-01-01 00:00:00 +0000, modifyTime: 2026-01-01 00:00:00 +0000, accessTime: 2026-01-01 00:00:00 +0000)
        let type = try #require(item.contentType)
        #expect(item.filename == "Document.rtfd")
        #expect(type == .rtfd)
        #expect(item.fileSystemFlags == .rwx)
        #expect(item.creationDate == date)
        #expect(item.contentModificationDate == date)
        #expect(
            try String(
                contentsOf: url.appending(path: "TXT.rtf"),
                encoding: .utf8
            ) == contents
        )
        #expect(progress.isFinished)
    }

    @Test func createFolderSucceeds() async throws {
        // mkdir parent/folder
        let oldDate = Date(timeIntervalSince1970: 1_767_225_600)
        let newDate = Date(timeIntervalSince1970: 1_767_312_000)

        let sandbox = TestSandbox()
        try sandbox.createFolder(at: "parent", modifyDate: oldDate)
        let (ext, client) = try await sandbox.getExtensionAndClient()

        let parentId = try await client.child(name: "parent")

        // Create FPItem(id: FPItemID(<osid>), parentId: FPItemID(<pid>), filename: folder, contentType: public.folder, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 7, executable, readable, writable), createTime: 2026-01-02 00:00:00 +0000, modifyTime: 2026-01-02 00:00:00 +0000, downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 1478, filename, parentItemIdentifier, creationDate, contentModificationDate, fileSystemFlags, typeAndCreator)
        let createFolderProgress = Progress()
        let (item, pendingFields, shouldFetch) = try await ext.createItem(
            basedOn: ItemTemplate(
                parentItemIdentifier: parentId,
                filename: "folder",
                contentType: .folder,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: .rwx,
                creationDate: newDate,
                contentModificationDate: newDate,
                isDownloaded: true,
                isMostRecentVersionDownloaded: true,
            ),
            fields: [
                .filename, .parentItemIdentifier, .creationDate,
                .contentModificationDate, .fileSystemFlags, .typeAndCreator,
            ],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: createFolderProgress
        )

        #expect(item.filename == "folder")
        #expect(item.contentType == .folder)
        #expect(item.fileSystemFlags == .rwx)
        #expect(item.creationDate == newDate)
        #expect(item.contentModificationDate == newDate)
        #expect(pendingFields.isEmpty)
        #expect(!shouldFetch)
        #expect(sandbox.exists(at: "parent/folder"))
        #expect(try sandbox.modifyDate(of: "parent/folder") == newDate)
        #expect(try sandbox.permissions(of: "parent/folder") == 0o755)

        // Modify FPItem(id: FPItemID(<pid>), parentId: FPItemID.rootContainer, filename: extension-create-folder, contentType: public.folder, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 22, readable, writable, pathExtensionHidden), modifyTime: 2026-01-02 00:00:00 +0000, downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 128, contentModificationDate)
        let updateFolderProgress = Progress()
        _ = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: parentId,
                filename: "parent",
                contentType: .directory,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                contentModificationDate: newDate,
                isDownloaded: true,
                isMostRecentVersionDownloaded: true,
            ),
            baseVersion: NSFileProviderItemVersion(),
            changedFields: [.contentModificationDate],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: updateFolderProgress
        )

        #expect(try sandbox.modifyDate(of: "parent") == newDate)
        #expect(updateFolderProgress.isFinished)
    }

    @Test func createFileSucceeds() async throws {
        // echo "Hello, World!" > parent/file.txt
        let oldDate = Date(timeIntervalSince1970: 1_767_225_600)
        let newDate = Date(timeIntervalSince1970: 1_767_312_000)

        let sandbox = TestSandbox()
        try sandbox.createFolder(at: "parent", modifyDate: oldDate)
        let (ext, client) = try await sandbox.getExtensionAndClient()

        let parentId = try await client.child(name: "parent")
        let contents = "Hello, World!"
        let fileToUploadUrl = try sandbox.createFile(
            at: UUID().uuidString,
            in: .group,
            contents: contents
        )

        // Create FPItem(id: FPItemID(<osid>), parentId: FPItemID(<pid>), filename: file.txt, contentType: public.plain-text, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 6, readable, writable), size: 14, createTime: 2026-01-02 00:00:00 +0000, modifyTime: 2026-01-02 00:00:00 +0000, downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 1479, contents, filename, parentItemIdentifier, creationDate, contentModificationDate, fileSystemFlags, typeAndCreator)
        let uploadProgress = Progress()
        let (item, pendingFields, shouldFetch) = try await ext.createItem(
            basedOn: ItemTemplate(
                parentItemIdentifier: parentId,
                filename: "file.txt",
                contentType: .text,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: .rw,
                documentSize: NSNumber(value: contents.count),
                creationDate: newDate,
                contentModificationDate: newDate,
                isDownloaded: true,
                isMostRecentVersionDownloaded: true,
            ),
            fields: [
                .contents, .filename, .parentItemIdentifier, .creationDate,
                .contentModificationDate, .fileSystemFlags, .typeAndCreator,
            ],
            contents: fileToUploadUrl,
            options: [],
            request: NSFileProviderRequest(),
            progress: uploadProgress
        )

        let type = try #require(item.contentType)
        #expect(item.filename == "file.txt")
        #expect(type.conforms(to: .text))
        #expect(item.fileSystemFlags == .rw)
        #expect(item.creationDate == newDate)
        #expect(item.contentModificationDate == newDate)
        #expect(pendingFields.isEmpty)
        #expect(!shouldFetch)
        #expect(sandbox.exists(at: "parent/file.txt"))
        #expect(try sandbox.modifyDate(of: "parent/file.txt") == newDate)
        #expect(try sandbox.contents(of: "parent/file.txt") == contents)
        #expect(uploadProgress.isFinished)
        #expect(try sandbox.permissions(of: "parent/file.txt") == 0o644)

        // Modify FPItem(id: FPItemID(<pid>), parentId: .rootContainer, filename: extension-create-file, contentType: public.folder, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 22, readable, writable, pathExtensionHidden), modifyTime: 2026-01-02 00:00:00 +0000, downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 128, contentModificationDate)
        let updateFolderProgress = Progress()
        _ = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: parentId,
                filename: "parent",
                contentType: .directory,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                contentModificationDate: newDate,
                isDownloaded: true,
                isMostRecentVersionDownloaded: true,
            ),
            baseVersion: NSFileProviderItemVersion(),
            changedFields: [.contentModificationDate],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: updateFolderProgress
        )

        #expect(try sandbox.modifyDate(of: "parent") == newDate)
        #expect(updateFolderProgress.isFinished)
    }

    @Test func createReadOnlyFileAppliesFlagsAfterUpload() async throws {
        // cp -a /tmp/readonly.txt .
        let date = Date(timeIntervalSince1970: 1_767_225_600)

        let sandbox = TestSandbox()
        let (ext, _) = try await sandbox.getExtensionAndClient()

        let contents = "read only"
        let fileToUploadUrl = try sandbox.createFile(
            at: UUID().uuidString,
            in: .group,
            contents: contents,
            permissions: 0o444
        )

        // Create FPItem(id: FPItemID(<osid>), parentId: .rootContainer, filename: readonly.txt, contentType: public.plain-text, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 2, readable), size: 10, createTime: 2026-01-01 00:00:00 +0000, modifyTime: 2026-01-01 00:00:00 +0000, downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 1479, contents, filename, parentItemIdentifier, creationDate, contentModificationDate, fileSystemFlags, typeAndCreator) with FPCreateItemOptions(rawValue: 0)
        let (item, pendingFields, _) = try await ext.createItem(
            basedOn: ItemTemplate(
                parentItemIdentifier: .rootContainer,
                filename: "readonly.txt",
                contentType: .plainText,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.userReadable],
                documentSize: NSNumber(value: contents.count),
                creationDate: date,
                contentModificationDate: date,
                isDownloaded: true,
                isMostRecentVersionDownloaded: true
            ),
            fields: [
                .contents, .filename, .parentItemIdentifier, .creationDate,
                .contentModificationDate, .fileSystemFlags, .typeAndCreator,
            ],
            contents: fileToUploadUrl,
            options: [],
            request: NSFileProviderRequest(),
            progress: Progress()
        )

        #expect(item.fileSystemFlags == [.userReadable])
        #expect(pendingFields.isEmpty)
        #expect(try sandbox.modifyDate(of: "readonly.txt") == date)
        #expect(try sandbox.contents(of: "readonly.txt") == contents)
        #expect(try sandbox.permissions(of: "readonly.txt") == 0o444)
    }

    @Test func createLargeFileSucceeds() async throws {
        // dd if=/dev/zero of=parent/file.dat bs=1m count=10
        let oldDate = Date(timeIntervalSince1970: 1_767_225_600)
        let newDate = Date(timeIntervalSince1970: 1_767_312_000)

        let sandbox = TestSandbox()
        try sandbox.createFolder(at: "parent", modifyDate: oldDate)
        let (ext, client) = try await sandbox.getExtensionAndClient()

        let parentId = try await client.child(name: "parent")
        let data = Data(count: 10_485_760)
        let fileToUploadUrl = try sandbox.createFile(
            at: UUID().uuidString,
            in: .group,
            data: data
        )

        // Create FPItem(id: FPItemID(<osid>), parentId: FPItemID(<pid>), filename: file.txt, contentType: public.plain-text, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 6, readable, writable), size: 10485760, createTime: 2026-01-02 00:00:00 +0000, modifyTime: 2026-01-02 00:00:00 +0000, downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 1479, contents, filename, parentItemIdentifier, creationDate, contentModificationDate, fileSystemFlags, typeAndCreator)
        let uploadProgress = Progress()
        let (item, pendingFields, shouldFetch) = try await ext.createItem(
            basedOn: ItemTemplate(
                parentItemIdentifier: parentId,
                filename: "file.dat",
                contentType: .text,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: .rw,
                documentSize: NSNumber(value: data.count),
                creationDate: newDate,
                contentModificationDate: newDate,
                isDownloaded: true,
                isMostRecentVersionDownloaded: true,
            ),
            fields: [
                .contents, .filename, .parentItemIdentifier, .creationDate,
                .contentModificationDate, .fileSystemFlags, .typeAndCreator,
            ],
            contents: fileToUploadUrl,
            options: [],
            request: NSFileProviderRequest(),
            progress: uploadProgress
        )

        let type = try #require(item.contentType)
        #expect(item.filename == "file.dat")
        #expect(type.conforms(to: .data))
        #expect(item.fileSystemFlags == .rw)
        #expect(item.creationDate == newDate)
        #expect(item.contentModificationDate == newDate)
        #expect(pendingFields.isEmpty)
        #expect(!shouldFetch)
        #expect(sandbox.exists(at: "parent/file.dat"))
        #expect(try sandbox.modifyDate(of: "parent/file.dat") == newDate)
        #expect(try sandbox.data(at: "parent/file.dat") == data)
        #expect(uploadProgress.isFinished)
        #expect(try sandbox.permissions(of: "parent/file.dat") == 0o644)

        // Modify FPItem(id: FPItemID(<pid>), parentId: .rootContainer, filename: extension-create-large-file, contentType: public.folder, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 22, readable, writable, pathExtensionHidden), modifyTime: 2026-01-02 00:00:00 +0000, downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 128, contentModificationDate)
        let updateFolderProgress = Progress()
        _ = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: parentId,
                filename: "parent",
                contentType: .directory,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                contentModificationDate: newDate,
                isDownloaded: true,
                isMostRecentVersionDownloaded: true,
            ),
            baseVersion: NSFileProviderItemVersion(),
            changedFields: [.contentModificationDate],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: updateFolderProgress
        )

        #expect(try sandbox.modifyDate(of: "parent") == newDate)
        #expect(updateFolderProgress.isFinished)
    }

    @Test func createPackageSucceeds() async throws {
        // cp -a /tmp/Document.rtfd .
        let date = Date(timeIntervalSince1970: 1_767_225_600)

        let sandbox = TestSandbox()
        let (ext, _) = try await sandbox.getExtensionAndClient()

        let contents = "{\rtf1 hello}"
        let packageUrl = try sandbox.createFolder(
            at: "Document.rtfd",
            in: .group
        )
        try sandbox.createFile(
            at: "Document.rtfd/TXT.rtf",
            in: .group,
            contents: contents
        )

        // Create item FPItem(id: FPItemID(<osid>), parentId: .rootContainer, filename: Document.rtfd, contentType: com.apple.rtfd, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 7, executable, readable, writable), size: 4096, createTime: 2026-01-01 00:00:00 +0000, modifyTime: 2026-01-01 00:00:00 +0000, downloaded, mostRecentVersionDownloaded), fields: FPItemFields(rawValue: 1479, contents, filename, parentItemIdentifier, creationDate, contentModificationDate, fileSystemFlags, typeAndCreator), contents: Optional(<url>), options: FPCreateItemOptions(rawValue: 0)
        let progress = Progress()
        let (item, pendingFields, shouldFetch) = try await ext.createItem(
            basedOn: ItemTemplate(
                parentItemIdentifier: .rootContainer,
                filename: "Document.rtfd",
                contentType: UTType.rtfd,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: .rwx,
                documentSize: 4096,
                creationDate: date,
                contentModificationDate: date,
                isDownloaded: true,
                isMostRecentVersionDownloaded: true,
            ),
            fields: [
                .contents, .filename, .parentItemIdentifier, .creationDate,
                .contentModificationDate, .fileSystemFlags, .typeAndCreator,
            ],
            contents: packageUrl,
            options: [],
            request: NSFileProviderRequest(),
            progress: progress
        )

        let type = try #require(item.contentType)
        #expect(item.filename == "Document.rtfd")
        #expect(type.conforms(to: .package))
        #expect(item.fileSystemFlags == .rwx)
        #expect(item.creationDate == date)
        #expect(item.contentModificationDate == date)
        #expect(pendingFields.isEmpty)
        #expect(!shouldFetch)
        #expect(sandbox.exists(at: "Document.rtfd"))
        #expect(sandbox.exists(at: "Document.rtfd/TXT.rtf"))
        #expect(try sandbox.modifyDate(of: "Document.rtfd") == date)
        #expect(try sandbox.contents(of: "Document.rtfd/TXT.rtf") == contents)
        #expect(progress.isFinished)
        #expect(try sandbox.permissions(of: "Document.rtfd") == 0o755)

    }

    @Test func createFolderWithPackageExtensionFails() async throws {
        let sandbox = TestSandbox()
        let (ext, _) = try await sandbox.getExtensionAndClient()

        await #expect(throws: CoreError.cannotSynchronize) {
            try await ext.createItem(
                basedOn: ItemTemplate(
                    parentItemIdentifier: .rootContainer,
                    filename: "Document.rtfd",
                    contentType: .folder,
                    capabilities: [.allowsReading, .allowsWriting],
                    fileSystemFlags: .rwx
                ),
                fields: [
                    .filename, .parentItemIdentifier, .fileSystemFlags,
                    .typeAndCreator,
                ],
                contents: nil,
                options: [],
                request: NSFileProviderRequest(),
                progress: Progress()
            )
        }
        #expect(!sandbox.exists(at: "Document.rtfd"))
    }

    @Test func createPackageWithFolderExtensionFails() async throws {
        let sandbox = TestSandbox()
        let (ext, _) = try await sandbox.getExtensionAndClient()

        await #expect(throws: CoreError.cannotSynchronize) {
            try await ext.createItem(
                basedOn: ItemTemplate(
                    parentItemIdentifier: .rootContainer,
                    filename: "Document",
                    contentType: .package,
                    capabilities: [.allowsReading, .allowsWriting],
                    fileSystemFlags: .rwx
                ),
                fields: [
                    .filename, .parentItemIdentifier, .fileSystemFlags,
                    .typeAndCreator,
                ],
                contents: nil,
                options: [],
                request: NSFileProviderRequest(),
                progress: Progress()
            )
        }
        #expect(!sandbox.exists(at: "Document"))
    }

    @Test func createFileOverRemoteFileMovesRemoteFileToTrash()
        async throws
    {
        let sandbox = TestSandbox()
        try sandbox.createFile(at: "notes.txt", contents: "remote")
        let (ext, _) = try await sandbox.getExtensionAndClient()

        try await sandbox.create(
            file: "notes.txt",
            in: .rootContainer,
            with: ext
        )

        #expect(try sandbox.contents(of: "notes.txt") == "notes.txt")
        #expect(
            try sandbox.contents(of: ".sshadow/trash/notes.txt") == "remote"
        )
    }

    @Test func createItemMatchingLocalRuleIsIgnored() async throws {
        let sandbox = TestSandbox()
        try sandbox.createFile(
            at: ".sshadowignore",
            in: .local,
            contents: "*.log\n"
        )
        let (ext, _) = try await sandbox.getExtensionAndClient()

        await #expect(throws: CoreError.ignored) {
            try await sandbox.create(
                file: "a.log",
                in: .rootContainer,
                with: ext
            )
        }
        try await sandbox.create(file: "a.txt", in: .rootContainer, with: ext)

        #expect(!sandbox.exists(at: "a.log"))
        #expect(sandbox.exists(at: "a.txt"))
    }

    @Test func createItemInNestedFolderUsesEachLevel() async throws {
        let sandbox = TestSandbox()
        try sandbox.createFolder(at: "parent")
        try sandbox.createFile(
            at: ".sshadowignore",
            in: .local,
            contents: "*.log\n"
        )
        try sandbox.createFile(
            at: "parent/.sshadowignore",
            in: .local,
            contents: "!keep.log\n"
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let parentId = try await client.child(name: "parent")

        try await sandbox.create(file: "keep.log", in: parentId, with: ext)
        await #expect(throws: CoreError.ignored) {
            try await sandbox.create(file: "a.log", in: parentId, with: ext)
        }

        #expect(sandbox.exists(at: "parent/keep.log"))
        #expect(!sandbox.exists(at: "parent/a.log"))
    }

    @Test func createItemUsesServerCopyOfUnreadableIgnoreFile() async throws {
        let sandbox = TestSandbox()
        try sandbox.createFile(at: ".sshadowignore", contents: "*.log\n")
        try sandbox.createFolder(at: ".sshadowignore", in: .local)
        let (ext, _) = try await sandbox.getExtensionAndClient()

        await #expect(throws: CoreError.ignored) {
            try await sandbox.create(file: "a.log", in: .rootContainer, with: ext)
        }

        #expect(!sandbox.exists(at: "a.log"))
    }

    @Test func renamingToIgnoredNameDeletesRemoteCopy() async throws {
        let sandbox = TestSandbox()
        try sandbox.createFile(at: "a.txt", contents: "a")
        try sandbox.createFile(
            at: ".sshadowignore",
            in: .local,
            contents: "*.log\n"
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let aId = try await client.child(name: "a.txt")

        await #expect(throws: CoreError.ignored) {
            try await sandbox.move(aId, to: .rootContainer, name: "a.log", with: ext)
        }
        try await sandbox.delete(
            aId,
            basedOn: sandbox.version(of: aId, with: ext),
            with: ext
        )

        #expect(!sandbox.exists(at: "a.txt"))
        #expect(!sandbox.exists(at: "a.log"))
    }

    @Test func renamingWithinIgnoredFolderKeepsRemoteCopy() async throws {
        let sandbox = TestSandbox()
        try sandbox.createFile(at: "data/a.txt", contents: "a")
        try sandbox.createFile(
            at: ".sshadowignore",
            in: .local,
            contents: "data/\n"
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let dataId = try await client.child(name: "data")
        let aId = try await client.child(of: dataId, name: "a.txt")

        await #expect(throws: CoreError.ignored) {
            try await sandbox.move(aId, to: dataId, name: "b.txt", with: ext)
        }
        try await sandbox.delete(
            aId,
            basedOn: sandbox.version(of: aId, with: ext),
            with: ext
        )

        #expect(sandbox.exists(at: "data/a.txt"))
        #expect(!sandbox.exists(at: "data/b.txt"))
    }

    @Test func trashingIgnoredItemKeepsRemoteCopy() async throws {
        let sandbox = TestSandbox()
        try sandbox.createFile(at: "b.txt", contents: "b")
        try sandbox.createFile(
            at: ".sshadowignore",
            in: .local,
            contents: "b.txt\n"
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let bId = try await client.child(name: "b.txt")

        await #expect(throws: CoreError.ignored) {
            try await sandbox.move(bId, to: .trashContainer, name: "b.txt", with: ext)
        }
        try await sandbox.delete(
            bId,
            basedOn: sandbox.version(of: bId, with: ext),
            with: ext
        )

        #expect(sandbox.exists(at: "b.txt"))
        #expect(!sandbox.exists(at: ".sshadow/trash/b.txt"))
    }

    @Test func deletingIgnoredItemKeepsRemoteCopy() async throws {
        let sandbox = TestSandbox()
        try sandbox.createFile(at: "b.txt", contents: "b")
        try sandbox.createFile(
            at: ".sshadowignore",
            in: .local,
            contents: "b.txt\n"
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let bId = try await client.child(name: "b.txt")

        try await sandbox.delete(
            bId,
            basedOn: sandbox.version(of: bId, with: ext),
            with: ext
        )

        #expect(sandbox.exists(at: "b.txt"))
    }

    @Test func editingNewlyIgnoredItemKeepsRemoteCopy() async throws {
        let sandbox = TestSandbox()
        try sandbox.createFile(at: "b.txt", contents: "b")
        try sandbox.createFile(
            at: ".sshadowignore",
            in: .local,
            contents: "b.txt\n"
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let bId = try await client.child(name: "b.txt")
        let edited = try sandbox.createFile(
            at: UUID().uuidString,
            in: .group,
            contents: "local b"
        )

        await #expect(throws: CoreError.ignored) {
            _ = try await ext.modifyItem(
                ItemTemplate(
                    itemIdentifier: bId,
                    filename: "b.txt",
                    contentType: .text,
                    fileSystemFlags: [.rw, .pathExtensionHidden],
                    documentSize: 7,
                    contentModificationDate: .now
                ),
                baseVersion: sandbox.version(of: bId, with: ext),
                changedFields: [.contents, .contentModificationDate],
                contents: edited,
                options: [],
                request: NSFileProviderRequest(),
                progress: Progress()
            )
        }
        try await sandbox.delete(
            bId,
            basedOn: sandbox.version(of: bId, with: ext),
            with: ext
        )

        #expect(try sandbox.contents(of: "b.txt") == "b")
    }

    @Test func movingOutOfIgnoredFolderMovesRemoteCopy() async throws {
        let sandbox = TestSandbox()
        try sandbox.createFile(at: "data/a.txt", contents: "a")
        try sandbox.createFile(
            at: ".sshadowignore",
            in: .local,
            contents: "data/\n"
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let dataId = try await client.child(name: "data")
        let aId = try await client.child(of: dataId, name: "a.txt")

        try await sandbox.move(aId, to: .rootContainer, name: "a.txt", with: ext)

        #expect(try sandbox.contents(of: "a.txt") == "a")
        #expect(!sandbox.exists(at: "data/a.txt"))
        #expect(sandbox.exists(at: "data"))
    }

    @Test func deleteChildOfDeletedFolderSucceeds() async throws {
        // rm -r folder, then the system deletes folder/file.txt too
        let sandbox = TestSandbox()
        try sandbox.createFile(at: "folder/file.txt", contents: "Hello")
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let folderId = try await client.child(name: "folder")
        let fileId = try await client.child(of: folderId, name: "file.txt")

        let fileVersion = try await sandbox.version(of: fileId, with: ext)
        try await sandbox.delete(
            folderId,
            basedOn: sandbox.version(of: folderId, with: ext),
            with: ext
        )
        try await sandbox.delete(fileId, basedOn: fileVersion, with: ext)

        #expect(!sandbox.exists(at: "folder"))
    }

    @Test func createSymlinkSucceeds() async throws {
        // ln -s target.md parent/symlink.md
        let oldDate = Date(timeIntervalSince1970: 1_767_225_600)
        let newDate = Date(timeIntervalSince1970: 1_767_312_000)

        let sandbox = TestSandbox()
        try sandbox.createFolder(at: "parent", modifyDate: oldDate)
        let contents = "Hello, World!"
        try sandbox.createFile(
            at: "parent/target.txt",
            contents: contents,
            modifyDate: oldDate
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let parentId = try await client.child(name: "parent")

        // Create FPItem(id: FPItemID(<osid>), parentId: <pid>, filename: symlink.md, contentType: public.symlink, target: target.md, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 7, executable, readable, writable), size: 9, createTime: 2026-01-02 00:00:00 +0000, modifyTime: 2026-01-02 00:00:00 +0000, downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 1479, contents, filename, parentItemIdentifier, creationDate, contentModificationDate, fileSystemFlags, typeAndCreator)
        let createSymlinkProgress = Progress()
        let (item, pendingFields, shouldFetch) = try await ext.createItem(
            basedOn: ItemTemplate(
                parentItemIdentifier: parentId,
                filename: "symlink.txt",
                contentType: .symbolicLink,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: .rwx,
                documentSize: NSNumber(value: contents.count),
                creationDate: newDate,
                contentModificationDate: newDate,
                symlinkTargetPath: "target.txt",
                isDownloaded: true,
                isMostRecentVersionDownloaded: true,
            ),
            fields: [
                .contents, .filename, .parentItemIdentifier, .creationDate,
                .contentModificationDate, .fileSystemFlags, .typeAndCreator,
            ],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: createSymlinkProgress
        )

        #expect(item.filename == "symlink.txt")
        #expect(item.contentType == .symbolicLink)
        #expect(item.fileSystemFlags == .rwx)
        #expect(item.creationDate == newDate)
        #expect(item.contentModificationDate == newDate)
        #expect(pendingFields.isEmpty)
        #expect(!shouldFetch)
        #expect(try sandbox.target(of: "parent/symlink.txt") == "target.txt")
        #expect(try sandbox.modifyDate(of: "parent/symlink.txt") == newDate)
        #expect(try sandbox.modifyDate(of: "parent/target.txt") == oldDate)
        #expect(createSymlinkProgress.isFinished)
    }

    @Test func createBrokenSymlinkSucceeds() async throws {
        // ln -s missing.txt broken.txt
        let date = Date(timeIntervalSince1970: 1_767_225_600)

        let sandbox = TestSandbox()
        let (ext, _) = try await sandbox.getExtensionAndClient()

        // Create FPItem(id: FPItemID(<osid>), parentId: .rootContainer, filename: broken.txt, contentType: public.symlink, target: missing.txt, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 7, executable, readable, writable), size: 11, createTime: 2026-01-01 00:00:00 +0000, modifyTime: 2026-01-01 00:00:00 +0000, downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 1479, contents, filename, parentItemIdentifier, creationDate, contentModificationDate, fileSystemFlags, typeAndCreator)
        let createSymlinkProgress = Progress()
        let (item, pendingFields, shouldFetch) = try await ext.createItem(
            basedOn: ItemTemplate(
                parentItemIdentifier: .rootContainer,
                filename: "broken.txt",
                contentType: .symbolicLink,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: .rwx,
                documentSize: NSNumber(value: 11),
                creationDate: date,
                contentModificationDate: date,
                symlinkTargetPath: "missing.txt",
                isDownloaded: true,
                isMostRecentVersionDownloaded: true,
            ),
            fields: [
                .contents, .filename, .parentItemIdentifier, .creationDate,
                .contentModificationDate, .fileSystemFlags, .typeAndCreator,
            ],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: createSymlinkProgress
        )

        #expect(item.filename == "broken.txt")
        #expect(item.contentType == .symbolicLink)
        #expect(item.fileSystemFlags == .rwx)
        #expect(item.creationDate == date)
        #expect(item.contentModificationDate == date)
        #expect(pendingFields.isEmpty)
        #expect(!shouldFetch)
        #expect(try sandbox.target(of: "broken.txt") == "missing.txt")
        #expect(try sandbox.modifyDate(of: "broken.txt") == date)
        #expect(createSymlinkProgress.isFinished)
    }

    @Test func renameFileSucceeds() async throws {
        // mv parent/src.txt parent/dest.txt
        let oldDate = Date(timeIntervalSince1970: 1_767_225_600)
        let newDate = Date(timeIntervalSince1970: 1_767_312_000)

        let sandbox = TestSandbox()
        try sandbox.createFolder(at: "parent", modifyDate: oldDate)
        try sandbox.createFile(
            at: "parent/src.txt",
            contents: "data",
            modifyDate: oldDate
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let parentId = try await client.child(name: "parent")
        let srcId = try await client.child(of: parentId, name: "src.txt")

        // Modify FPItem(id: FPItemID(<id>), parentId: FPItemID(<pid>), filename: dest.txt, contentType: public.plain-text, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 22, readable, writable, pathExtensionHidden), downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 2, filename)
        let renameProgress = Progress()
        let (maybeItem, pendingFields, shouldFetch) = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: srcId,
                parentItemIdentifier: parentId,
                filename: "dest.txt",
                contentType: .text,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                isDownloaded: true,
                isMostRecentVersionDownloaded: true,
            ),
            baseVersion: NSFileProviderItemVersion(),
            changedFields: [.filename],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: renameProgress
        )

        let item = try #require(maybeItem)
        #expect(item.filename == "dest.txt")
        #expect(item.fileSystemFlags == .rw)
        #expect(item.contentModificationDate == oldDate)
        #expect(pendingFields.isEmpty)
        #expect(!shouldFetch)
        #expect(sandbox.exists(at: "parent/dest.txt"))
        #expect(!sandbox.exists(at: "parent/src.txt"))
        #expect(renameProgress.isFinished)

        // Modify FPItem(id: FPItemID(<pid>), parentId: FPItemID.rootContainer, filename: parent, contentType: public.folder, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 22, readable, writable, pathExtensionHidden), modifyTime: 2026-01-02 00:00:00 +0000, downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 128, contentModificationDate)
        let updateFolderProgress = Progress()
        _ = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: parentId,
                filename: "parent",
                contentType: .directory,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                contentModificationDate: newDate,
                isDownloaded: true,
                isMostRecentVersionDownloaded: true,
            ),
            baseVersion: NSFileProviderItemVersion(),
            changedFields: [.contentModificationDate],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: updateFolderProgress
        )

        #expect(try sandbox.modifyDate(of: "parent") == newDate)
        #expect(updateFolderProgress.isFinished)
    }

    @Test func moveFileSucceeds() async throws {
        // mv src/file.txt dest/
        let oldDate = Date(timeIntervalSince1970: 1_767_225_600)
        let newDate = Date(timeIntervalSince1970: 1_767_312_000)

        let sandbox = TestSandbox()
        try sandbox.createFolder(at: "src", modifyDate: oldDate)
        try sandbox.createFile(
            at: "src/file.txt",
            contents: "data",
            modifyDate: oldDate
        )
        try sandbox.createFolder(at: "dest", modifyDate: oldDate)
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let srcId = try await client.child(name: "src")
        let fileId = try await client.child(of: srcId, name: "file.txt")
        let destId = try await client.child(name: "dest")

        // Modify FPItem(id: FPItemID(<pid>), parentId: FPItemID(<npid>), filename: file.txt, contentType: public.plain-text, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 22, readable, writable, pathExtensionHidden), downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 4, parentItemIdentifier)
        let moveProgress = Progress()
        let (maybeItem, pendingFields, shouldFetch) = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: fileId,
                parentItemIdentifier: destId,
                filename: "file.txt",
                contentType: .text,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                isDownloaded: true,
                isMostRecentVersionDownloaded: true
            ),
            baseVersion: NSFileProviderItemVersion(),
            changedFields: [.parentItemIdentifier],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: moveProgress
        )

        let item = try #require(maybeItem)
        #expect(item.filename == "file.txt")
        #expect(item.fileSystemFlags == .rw)
        #expect(item.contentModificationDate == oldDate)
        #expect(pendingFields.isEmpty)
        #expect(!shouldFetch)
        #expect(sandbox.exists(at: "dest/file.txt"))
        #expect(!sandbox.exists(at: "src/file.txt"))
        #expect(moveProgress.isFinished)

        // Modify FPItem(id: FPItemID(<npid>), parentId: FPItemID(<ppid>), filename: dest, contentType: public.folder, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 22, readable, writable, pathExtensionHidden), modifyTime: 2026-01-02 00:00:00 +0000, downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 128, contentModificationDate)
        let updateDestFolderProgress = Progress()
        _ = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: destId,
                filename: "dest",
                contentType: .directory,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                contentModificationDate: newDate,
                isDownloaded: true,
                isMostRecentVersionDownloaded: true,
            ),
            baseVersion: NSFileProviderItemVersion(),
            changedFields: [.contentModificationDate],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: updateDestFolderProgress
        )

        #expect(try sandbox.modifyDate(of: "dest") == newDate)
        #expect(updateDestFolderProgress.isFinished)

        // Modify FPItem(id: FPItemID(<opid>), parentId: FPItemID(<ppid>), filename: src, contentType: public.folder, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 22, readable, writable, pathExtensionHidden), modifyTime: 2026-01-02 00:00:00 +0000, downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 128, contentModificationDate)
        let updateSrcFolderProgress = Progress()
        _ = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: srcId,
                filename: "src",
                contentType: .directory,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                contentModificationDate: newDate,
                isDownloaded: true,
                isMostRecentVersionDownloaded: true,
            ),
            baseVersion: NSFileProviderItemVersion(),
            changedFields: [.contentModificationDate],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: updateSrcFolderProgress
        )

        #expect(try sandbox.modifyDate(of: "src") == newDate)
        #expect(updateSrcFolderProgress.isFinished)
    }

    @Test func moveAndRenameFileSucceeds() async throws {
        // mv src/old.txt dest/new.txt
        let sandbox = TestSandbox()
        try sandbox.createFile(at: "src/old.txt", contents: "data")
        try sandbox.createFolder(at: "dest")
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let srcId = try await client.child(name: "src")
        let fileId = try await client.child(of: srcId, name: "old.txt")
        let destId = try await client.child(name: "dest")

        let progress = Progress()
        let (maybeItem, pendingFields, shouldFetch) = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: fileId,
                parentItemIdentifier: destId,
                filename: "new.txt",
                contentType: .text,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                isDownloaded: true,
                isMostRecentVersionDownloaded: true
            ),
            baseVersion: NSFileProviderItemVersion(),
            changedFields: [.filename, .parentItemIdentifier],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: progress
        )

        let item = try #require(maybeItem)
        #expect(item.filename == "new.txt")
        #expect(item.fileSystemFlags == .rw)
        #expect(pendingFields.isEmpty)
        #expect(!shouldFetch)
        #expect(sandbox.exists(at: "dest/new.txt"))
        #expect(!sandbox.exists(at: "src/old.txt"))
        #expect(progress.isFinished)
    }

    @Test func moveFilePreservesIdentifier() async throws {
        // mv file.txt dest/
        let sandbox = TestSandbox()
        try sandbox.createFile(at: "file.txt", contents: "data")
        try sandbox.createFolder(at: "dest")
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let srcId = try await client.child(name: "file.txt")
        let destFolderId = try await client.child(name: "dest")

        let (maybeItem, pendingFields, shouldFetch) = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: srcId,
                parentItemIdentifier: destFolderId,
                filename: "file.txt",
                contentType: .text,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                isDownloaded: true,
                isMostRecentVersionDownloaded: true
            ),
            baseVersion: NSFileProviderItemVersion(),
            changedFields: [.parentItemIdentifier],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: Progress()
        )

        let item = try #require(maybeItem)
        #expect(item.filename == "file.txt")
        #expect(item.id == srcId)
        #expect(item.parentItemIdentifier == destFolderId)
        #expect(item.fileSystemFlags == .rw)
        #expect(pendingFields.isEmpty)
        #expect(!shouldFetch)
    }

    @Test func trashFileSucceeds() async throws {
        // mv file.txt .sshadow/trash/file.txt
        let sandbox = TestSandbox()
        try sandbox.createFile(at: "file.txt", contents: "data")
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let fileId = try await client.child(name: "file.txt")

        // Modify FPItem(id: FPItemID(<id>), parentId: FPItemID.trashContainer, filename: file.txt, contentType: public.plain-text, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 22, readable, writable, pathExtensionHidden), downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 4, parentItemIdentifier)
        let trashProgress = Progress()
        let (maybeItem, pendingFields, shouldFetch) = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: fileId,
                parentItemIdentifier: .trashContainer,
                filename: "file.txt",
                contentType: .text,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                isDownloaded: true,
                isMostRecentVersionDownloaded: true,
            ),
            baseVersion: NSFileProviderItemVersion(),
            changedFields: [.parentItemIdentifier],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: trashProgress
        )

        let item = try #require(maybeItem)
        #expect(item.filename == "file.txt")
        #expect(item.id == fileId)
        #expect(item.parentId == .trashContainer)
        #expect(item.fileSystemFlags == .rw)
        #expect(pendingFields.isEmpty)
        #expect(!shouldFetch)
        #expect(sandbox.exists(at: ".sshadow/trash/file.txt"))
        #expect(!sandbox.exists(at: "file.txt"))
        #expect(trashProgress.isFinished)
    }

    @Test func editFileSucceeds() async throws {
        // echo "World!" >> parent/file.txt
        let oldDate = Date(timeIntervalSince1970: 1_767_225_600)
        let newDate = Date(timeIntervalSince1970: 1_767_312_000)

        let sandbox = TestSandbox()
        try sandbox.createFolder(at: "parent", modifyDate: oldDate)
        let oldContents = "Hello, "
        try sandbox.createFile(
            at: "parent/file.txt",
            contents: oldContents,
            modifyDate: oldDate
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let parentId = try await client.child(name: "parent")
        let fileId = try await client.child(of: parentId, name: "file.txt")

        // Fetch FPItemID(<id>)
        let fetchOldProgress = Progress()
        let (oldUrl, oldItem) = try await ext.fetchContents(
            for: fileId,
            version: nil,
            request: NSFileProviderRequest(),
            progress: fetchOldProgress
        )

        let oldType = try #require(oldItem.contentType)
        #expect(oldItem.filename == "file.txt")
        #expect(oldType.conforms(to: .text))
        #expect(try String(contentsOf: oldUrl, encoding: .utf8) == oldContents)
        #expect(fetchOldProgress.isFinished)

        // Modify FPItem(id: FPItemID(<id>), parentId: FPItemID(<pid>), filename: file.txt, contentType: public.plain-text, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 22, readable, writable, pathExtensionHidden), size: 14, modifyTime: 2026-01-02 00:00:00 +0000, downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 129, contents, contentModificationDate)
        let newContents = "Hello, World!\n"
        let newContentsUrl = try sandbox.createFile(
            at: UUID().uuidString,
            in: .group,
            contents: newContents
        )

        let modifyProgress = Progress()
        _ = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: fileId,
                parentItemIdentifier: parentId,
                filename: "file.txt",
                contentType: .text,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                documentSize: NSNumber(value: newContents.count),
                contentModificationDate: newDate,
            ),
            baseVersion: sandbox.version(of: fileId, with: ext),
            changedFields: [.contents, .contentModificationDate],
            contents: newContentsUrl,
            options: [],
            request: NSFileProviderRequest(),
            progress: modifyProgress
        )

        #expect(try sandbox.modifyDate(of: "parent/file.txt") == newDate)
        #expect(try sandbox.contents(of: "parent/file.txt") == newContents)
        #expect(modifyProgress.isFinished)

        // Fetch FPItemID(<id>)
        let fetchNewProgress = Progress()
        let (newUrl, newItem) = try await ext.fetchContents(
            for: fileId,
            version: nil,
            request: NSFileProviderRequest(),
            progress: fetchNewProgress
        )

        let newType = try #require(newItem.contentType)
        #expect(newItem.filename == "file.txt")
        #expect(newType.conforms(to: .text))
        #expect(try String(contentsOf: newUrl, encoding: .utf8) == newContents)
        #expect(fetchNewProgress.isFinished)
    }

    @Test func editPackageSucceeds() async throws {
        // Edit Document.rtfd in TextEdit and save
        let oldDate = Date(timeIntervalSince1970: 1_767_225_600)
        let newDate = Date(timeIntervalSince1970: 1_767_312_000)

        let sandbox = TestSandbox()
        try sandbox.createFile(
            at: "Document.rtfd/TXT.rtf",
            contents: "{\\rtf1 old}",
            modifyDate: oldDate
        )
        try sandbox.createFile(
            at: "Document.rtfd/stale.png",
            contents: "png",
            modifyDate: oldDate
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let packageId = try await client.child(name: "Document.rtfd")

        let newContents = "{\\rtf1 new}"
        let packageUrl = try sandbox.createFolder(
            at: UUID().uuidString,
            in: .group
        )
        try sandbox.createFile(
            at: "\(packageUrl.lastPathComponent)/TXT.rtf",
            in: .group,
            contents: newContents
        )

        // Modify item FPItem(id: <id>, parentId: .rootContainer, filename: Document.rtfd, contentType: com.apple.rtfd, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 22, readable, writable, pathExtensionHidden), size: 4096, modifyTime: <date>, downloaded, mostRecentVersionDownloaded), fields: FPItemFields(rawValue: 129, contents, contentModificationDate), contents: Optional(<url>), options: FPModifyItemOptions(rawValue: 0)
        let progress = Progress()
        let (item, pendingFields, shouldFetch) = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: packageId,
                parentItemIdentifier: .rootContainer,
                filename: "Document.rtfd",
                contentType: UTType.rtfd,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                documentSize: 4096,
                contentModificationDate: newDate,
            ),
            baseVersion: sandbox.version(of: packageId, with: ext),
            changedFields: [.contents, .contentModificationDate],
            contents: packageUrl,
            options: [],
            request: NSFileProviderRequest(),
            progress: progress
        )

        let modified = try #require(item)
        let type = try #require(modified.contentType)
        #expect(modified.itemIdentifier == packageId)
        #expect(type.conforms(to: .package))
        #expect(pendingFields.isEmpty)
        #expect(!shouldFetch)
        #expect(try await client.child(name: "Document.rtfd") == packageId)
        #expect(
            try sandbox.contents(of: "Document.rtfd/TXT.rtf") == newContents
        )
        #expect(!sandbox.exists(at: "Document.rtfd/stale.png"))
        #expect(try sandbox.modifyDate(of: "Document.rtfd") == newDate)
        #expect(progress.isFinished)
    }

    @Test func setFileReadWriteSucceeds() async throws {
        // chmod 600 file.txt
        let sandbox = TestSandbox()
        try sandbox.createFile(
            at: "file.txt",
            contents: "data",
            permissions: 0o000
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let fileId = try await client.child(name: "file.txt")

        // Modify FPItem(id: FPItemID(<id>), parentId: FPItemID(<pid>), filename: file.txt, contentType: public.plain-text, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 22, readable, writable, pathExtensionHidden), downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 256, fileSystemFlags)
        let modifyProgress = Progress()
        let (maybeItem, _, _) = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: fileId,
                filename: "file.txt",
                contentType: .text,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden]
            ),
            baseVersion: NSFileProviderItemVersion(),
            changedFields: [.fileSystemFlags],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: modifyProgress
        )

        let item = try #require(maybeItem)
        #expect(item.fileSystemFlags == .rw)
        #expect(try sandbox.permissions(of: "file.txt") == 0o644)
        #expect(modifyProgress.isFinished)
    }

    @Test func setFolderReadWriteExecuteSucceeds() async throws {
        // chmod 700 folder
        let sandbox = TestSandbox()
        try sandbox.createFolder(at: "folder", permissions: 0o000)
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let folderId = try await client.child(name: "folder")

        // Modify FPItem(id: FPItemID(<id>), parentId: FPItemID(<pid>), filename: folder, contentType: public.folder, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 7, executable, readable, writable), downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 256, fileSystemFlags)
        let modifyProgress = Progress()
        let (maybeItem, _, _) = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: folderId,
                filename: "folder",
                contentType: .text,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: .rwx
            ),
            baseVersion: NSFileProviderItemVersion(),
            changedFields: [.fileSystemFlags],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: modifyProgress
        )

        let item = try #require(maybeItem)
        #expect(item.fileSystemFlags == .rwx)
        #expect(try sandbox.permissions(of: "folder") == 0o755)
        #expect(modifyProgress.isFinished)
    }

    @Test func setSymlinkReadWriteDoesNothing() async throws {
        // chmod -h 666 broken.txt
        let date = Date(timeIntervalSince1970: 1_767_225_600)

        let sandbox = TestSandbox()
        try sandbox.createSymlink(
            at: "broken.txt",
            target: "missing.txt",
            modifyDate: date
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let itemId = try await client.child(name: "broken.txt")

        // Modify FPItem(id: FPItemID(<id>), parentId: .rootContainer, filename: broken.txt, contentType: public.symlink, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 6, readable, writable), downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 256, fileSystemFlags)
        let updateSymlinkProgress = Progress()
        let (maybeItem, _, _) = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: itemId,
                filename: "broken.txt",
                contentType: .symbolicLink,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                isDownloaded: true,
                isMostRecentVersionDownloaded: true,
            ),
            baseVersion: NSFileProviderItemVersion(),
            changedFields: [.fileSystemFlags],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: updateSymlinkProgress
        )

        let item = try #require(maybeItem)
        #expect(item.fileSystemFlags == .rwx)
        #expect(try sandbox.permissions(of: "broken.txt") == 0o755)
        #expect(updateSymlinkProgress.isFinished)
    }

    @Test func setSymlinkModifyTimeSucceeds() async throws {
        // touch -hd "2026-04-04 00:00:00" broken.txt
        let oldDate = Date(timeIntervalSince1970: 1_767_225_600)
        let newDate = Date(timeIntervalSince1970: 1_767_312_000)

        let sandbox = TestSandbox()
        try sandbox.createSymlink(
            at: "broken.txt",
            target: "missing.txt",
            modifyDate: oldDate
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let itemId = try await client.child(name: "broken.txt")

        // Modify FPItem(id: FPItemID(<id>), parentId: .rootContainer, filename: broken.txt, contentType: public.symlink, capabilities: FPItemCapabilities(rawValue: 3, reading, writing), fileSystemFlags: FPFileSystemFlags(rawValue: 22, readable, writable, pathExtensionHidden), createTime: 2026-01-02 00:00:00 +0000, modifyTime: 2026-01-02 00:00:00 +0000, downloaded, mostRecentVersionDownloaded) for FPItemFields(rawValue: 192, creationDate, contentModificationDate)
        let updateSymlinkProgress = Progress()
        let (maybeItem, _, _) = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: itemId,
                filename: "broken.txt",
                contentType: .symbolicLink,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                creationDate: newDate,
                contentModificationDate: newDate,
                isDownloaded: true,
                isMostRecentVersionDownloaded: true,
            ),
            baseVersion: NSFileProviderItemVersion(),
            changedFields: [.creationDate, .contentModificationDate],
            contents: nil,
            options: [],
            request: NSFileProviderRequest(),
            progress: updateSymlinkProgress
        )

        let item = try #require(maybeItem)
        #expect(item.contentModificationDate == newDate)
        #expect(try sandbox.modifyDate(of: "broken.txt") == newDate)
        #expect(updateSymlinkProgress.isFinished)
    }

    @Test func deleteFolderSucceeds() async throws {
        // rmdir folder
        let sandbox = TestSandbox()
        try sandbox.createFolder(at: "folder")
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let folderId = try await client.child(name: "folder")

        // Delete FPItemID(<id>)
        let progress = Progress()
        try await ext.deleteItem(
            identifier: folderId,
            baseVersion: sandbox.version(of: folderId, with: ext),
            request: NSFileProviderRequest(),
            progress: progress
        )

        #expect(!sandbox.exists(at: "folder"))
        #expect(progress.isFinished)
    }

    @Test func deleteFileSucceeds() async throws {
        // rm file.txt
        let sandbox = TestSandbox()
        try sandbox.createFile(at: "file.txt", contents: "Hello, World!")
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let fileId = try await client.child(name: "file.txt")

        // Delete FPItemID(<id>)
        let progress = Progress()
        try await ext.deleteItem(
            identifier: fileId,
            baseVersion: sandbox.version(of: fileId, with: ext),
            request: NSFileProviderRequest(),
            progress: progress
        )

        #expect(!sandbox.exists(at: "file.txt"))
        #expect(progress.isFinished)
    }

    @Test func modifyItemWithStaleBaseVersionOverwritesServer() async throws {
        // echo local > file.txt, after the server changed it
        let oldDate = Date(timeIntervalSince1970: 1_767_225_600)
        let serverDate = Date(timeIntervalSince1970: 1_767_312_000)
        let localDate = Date(timeIntervalSince1970: 1_767_398_400)

        let sandbox = TestSandbox()
        try sandbox.createFile(
            at: "file.txt",
            contents: "original",
            modifyDate: oldDate
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let fileId = try await client.child(name: "file.txt")
        let baseVersion = try #require(
            await ext.item(
                for: fileId,
                request: NSFileProviderRequest(),
                progress: Progress()
            ).itemVersion
        )

        try sandbox.createFile(
            at: "file.txt",
            contents: "edited on the server",
            modifyDate: serverDate
        )

        let localContents = "edited locally"
        let localContentsUrl = try sandbox.createFile(
            at: UUID().uuidString,
            in: .group,
            contents: localContents
        )
        _ = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: fileId,
                parentItemIdentifier: .rootContainer,
                filename: "file.txt",
                contentType: .text,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                documentSize: NSNumber(value: localContents.count),
                contentModificationDate: localDate,
            ),
            baseVersion: baseVersion,
            changedFields: [.contents, .contentModificationDate],
            contents: localContentsUrl,
            options: [],
            request: NSFileProviderRequest(),
            progress: Progress()
        )

        #expect(try sandbox.contents(of: "file.txt") == localContents)
        #expect(try sandbox.modifyDate(of: "file.txt") == localDate)
    }

    @Test func modifyItemDeletedOnServerRecreatesIt() async throws {
        // echo local > file.txt, after the server deleted it
        let sandbox = TestSandbox()
        try sandbox.createFile(at: "file.txt", contents: "original")
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let fileId = try await client.child(name: "file.txt")
        let baseVersion = try #require(
            await ext.item(
                for: fileId,
                request: NSFileProviderRequest(),
                progress: Progress()
            ).itemVersion
        )

        _ = try sandbox.removeItem(at: "file.txt")

        let localContents = "edited locally"
        let localContentsUrl = try sandbox.createFile(
            at: UUID().uuidString,
            in: .group,
            contents: localContents
        )
        _ = try await ext.modifyItem(
            ItemTemplate(
                itemIdentifier: fileId,
                parentItemIdentifier: .rootContainer,
                filename: "file.txt",
                contentType: .text,
                capabilities: [.allowsReading, .allowsWriting],
                fileSystemFlags: [.rw, .pathExtensionHidden],
                documentSize: NSNumber(value: localContents.count),
            ),
            baseVersion: baseVersion,
            changedFields: [.contents],
            contents: localContentsUrl,
            options: [],
            request: NSFileProviderRequest(),
            progress: Progress()
        )

        #expect(try sandbox.contents(of: "file.txt") == localContents)
    }

    @Test func deleteItemWithStaleBaseVersionDeletes() async throws {
        // rm file.txt, after the server changed it
        let oldDate = Date(timeIntervalSince1970: 1_767_225_600)
        let serverDate = Date(timeIntervalSince1970: 1_767_312_000)

        let sandbox = TestSandbox()
        try sandbox.createFile(
            at: "file.txt",
            contents: "original",
            modifyDate: oldDate
        )
        let (ext, client) = try await sandbox.getExtensionAndClient()
        let fileId = try await client.child(name: "file.txt")
        let baseVersion = try #require(
            await ext.item(
                for: fileId,
                request: NSFileProviderRequest(),
                progress: Progress()
            ).itemVersion
        )

        try sandbox.createFile(
            at: "file.txt",
            contents: "edited on the server",
            modifyDate: serverDate
        )

        try await ext.deleteItem(
            identifier: fileId,
            baseVersion: baseVersion,
            request: NSFileProviderRequest(),
            progress: Progress()
        )

        #expect(!sandbox.exists(at: "file.txt"))
    }

    @Test func materializedItemsChangeRefreshesCore() async throws {
        let sandbox = TestSandbox()
        let (ext, _) = try await sandbox.getExtensionAndClient()

        await ext.materializedItemsDidChange()

        let deadline = ContinuousClock.now + .seconds(10)
        while sandbox.materializedItems.changeEnumerations == 0 {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

final class ItemTemplate: NSObject, NSFileProviderItem {
    var itemIdentifier: NSFileProviderItemIdentifier
    var parentItemIdentifier: NSFileProviderItemIdentifier
    var filename: String
    var contentType: UTType
    var typeAndCreator: NSFileProviderTypeAndCreator
    var capabilities: NSFileProviderItemCapabilities
    var fileSystemFlags: NSFileProviderFileSystemFlags
    var documentSize: NSNumber?
    var creationDate: Date?
    var contentModificationDate: Date?
    var lastUsedDate: Date?
    var symlinkTargetPath: String?
    var isDownloaded: Bool
    var isMostRecentVersionDownloaded: Bool

    init(
        itemIdentifier: NSFileProviderItemIdentifier =
            NSFileProviderItemIdentifier(UUID().uuidString),
        parentItemIdentifier: NSFileProviderItemIdentifier = .rootContainer,
        filename: String,
        contentType: UTType,
        typeAndCreator: NSFileProviderTypeAndCreator =
            NSFileProviderTypeAndCreator(),
        capabilities: NSFileProviderItemCapabilities = [],
        fileSystemFlags: NSFileProviderFileSystemFlags = .rwx,
        documentSize: NSNumber? = nil,
        creationDate: Date? = nil,
        contentModificationDate: Date? = nil,
        lastUsedDate: Date? = nil,
        symlinkTargetPath: String? = nil,
        isDownloaded: Bool = false,
        isMostRecentVersionDownloaded: Bool = false,
    ) {
        self.itemIdentifier = itemIdentifier
        self.parentItemIdentifier = parentItemIdentifier
        self.filename = filename
        self.contentType = contentType
        self.typeAndCreator = typeAndCreator
        self.capabilities = capabilities
        self.fileSystemFlags = fileSystemFlags
        self.documentSize = documentSize
        self.creationDate = creationDate
        self.contentModificationDate = contentModificationDate
        self.lastUsedDate = lastUsedDate
        self.symlinkTargetPath = symlinkTargetPath
        self.isDownloaded = isDownloaded
        self.isMostRecentVersionDownloaded = isMostRecentVersionDownloaded
    }
}

struct CollectionFolderMetadataTests {
    @Test func virtualDeviceMetadataIsAcknowledgedWithoutRemoteRequests() async throws {
        let device = CollectionDevice(id: UUID(), name: "Server", enabled: true)
        let ext = Extension(client: CoreClient(domain: TailMountCollection.domain)) { _ in
            Issue.record("Virtual metadata must not access a remote folder")
            throw CoreError.serverUnreachable
        }
        let item = FPItem(item: device.item)
        let (updated, pending, fetch) = try await ext.modifyItem(
            item, baseVersion: NSFileProviderItemVersion(),
            changedFields: [.contentModificationDate, .fileSystemFlags],
            contents: nil, request: NSFileProviderRequest(), progress: Progress())
        #expect(updated?.itemIdentifier == item.itemIdentifier)
        #expect(pending.isEmpty)
        #expect(!fetch)
        await #expect(throws: CoreError.permissionDenied) {
            try await ext.modifyItem(item, baseVersion: NSFileProviderItemVersion(),
                changedFields: [.filename], contents: nil,
                request: NSFileProviderRequest(), progress: Progress())
        }
    }
}
