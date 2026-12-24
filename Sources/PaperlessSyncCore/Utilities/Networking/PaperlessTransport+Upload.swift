// SPDX-License-Identifier: GPL-3.0-only
//
//  PaperlessTransport+Upload.swift
//  Multipart upload and the retry-on-auth-failure wrapper.
//
//  An extension on the same actor, so isolation is unchanged.

import CryptoKit
import Foundation
import OSLog
import PaperlessSyncShared
import UniformTypeIdentifiers

extension PaperlessTransport {

    // MARK: - Upload

    /// Uploads a file to Paperless-ngx with automatic retry on auth failure.
    ///
    /// Returns the consume-task identifier when the server supplied one. A nil return means the
    /// upload was accepted but cannot be confirmed later.
    @discardableResult
    func upload(
        filePath: String,
        tagIDs: [Int],
        correspondentID: Int?,
        documentTypeID: Int?,
        config: UploadConfig,
        timeout: TimeInterval? = nil,
        progressHandler: (@Sendable (UploadProgress) -> Void)? = nil
    ) async throws -> String? {
        var currentConfig = config

        return try await withTokenRefresh(
            operation: {
                try await performUpload(
                    filePath: filePath,
                    tagIDs: tagIDs,
                    correspondentID: correspondentID,
                    documentTypeID: documentTypeID,
                    config: currentConfig,
                    timeout: timeout,
                    progressHandler: progressHandler
                )
            },
            onUnauthorized: {
                if !config.username.isEmpty && !config.password.isEmpty {
                    Logger.info("Upload failed (401). Attempting token refresh...", log: .network)
                    guard let baseURL = URL(string: config.paperlessURL) else { throw NetworkError.invalidURL }

                    let newToken = try await refreshToken(
                        baseURL: baseURL,
                        username: config.username,
                        password: config.password,
                        rejectedToken: currentConfig.apiToken,
                        extraHeaders: config.extraHeaders
                    )

                    // Update config with new token for retry
                    currentConfig = UploadConfig(
                        paperlessURL: config.paperlessURL,
                        apiToken: newToken,
                        username: config.username,
                        password: config.password,
                        applyFolderTags: config.applyFolderTags,
                        skipDuplicates: config.skipDuplicates,
                        correspondentMappings: config.correspondentMappings,
                        folderTagRules: config.folderTagRules,
                        filenameTagRules: config.filenameTagRules,
                        filenameCorrespondentRules: config.filenameCorrespondentRules,
                        documentTypeRules: config.documentTypeRules,
                        postUploadAction: config.postUploadAction,
                        archiveFolderPath: config.archiveFolderPath,
                        extraHeaders: config.extraHeaders
                    )
                } else {
                    throw NetworkError.unauthorized
                }
            }
        )
    }

    /// The metadata fields that ride alongside the document in the multipart body.
    struct MultipartFields {
        let tagIDs: [Int]
        let correspondentID: Int?
        let documentTypeID: Int?
    }

    func performUpload(
        filePath: String,
        tagIDs: [Int],
        correspondentID: Int?,
        documentTypeID: Int?,
        config: UploadConfig,
        timeout: TimeInterval? = nil,
        progressHandler: (@Sendable (UploadProgress) -> Void)? = nil
    ) async throws -> String? {
        guard let baseURL = URL(string: config.paperlessURL) else { throw NetworkError.invalidURL }
        try validateURLScheme(baseURL)
        let uploadURL = baseURL.appendingPathComponent("api/documents/post_document/")

        let fileURL = URL(fileURLWithPath: filePath)
        let filename = fileURL.lastPathComponent
        let boundary = "Boundary-\(UUID().uuidString)"

        var request = URLRequest(url: uploadURL)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        applyHeaders(to: &request, token: config.apiToken, extraHeaders: config.extraHeaders)

        let bodyFileURL = try writeMultipartBody(
            fileURL: fileURL,
            fields: MultipartFields(tagIDs: tagIDs, correspondentID: correspondentID, documentTypeID: documentTypeID),
            boundary: boundary
        )
        defer { try? FileManager.default.removeItem(at: bodyFileURL) }

        // Progress counts multipart body bytes, so a retry after a token refresh restarts from zero.
        let progressDelegate = progressHandler.map { handler in
            let bodyBytes = (try? FileManager.default.attributesOfItem(atPath: bodyFileURL.path)[.size] as? Int64) ?? 0
            return UploadProgressTaskDelegate(filename: filename, knownBodyBytes: bodyBytes, handler: handler)
        }
        let (data, response) = try await uploadFile(
            for: request, fromFile: bodyFileURL, timeout: timeout, progressDelegate: progressDelegate
        )
        return try validateUploadResponse(data: data, response: response, filename: filename)
    }

    /// Streams the multipart body into a temporary file so a large document never has to be held
    /// in memory. The caller owns the returned file and must delete it.
    func writeMultipartBody(fileURL: URL, fields: MultipartFields, boundary: String) throws -> URL {
        let scratchDirectory = try Self.ensureUploadScratchDirectoryExists()
        let bodyFileURL = scratchDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(
            atPath: bodyFileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else {
            throw NetworkError.badRequest("Could not create the upload scratch file")
        }
        do {
            try fillMultipartBody(into: bodyFileURL, fileURL: fileURL, fields: fields, boundary: boundary)
        } catch {
            try? FileManager.default.removeItem(at: bodyFileURL)
            throw error
        }
        return bodyFileURL
    }

    private func fillMultipartBody(into bodyFileURL: URL, fileURL: URL, fields: MultipartFields, boundary: String) throws {
        let handle = try FileHandle(forWritingTo: bodyFileURL)
        var handleClosed = false
        defer { if !handleClosed { try? handle.close() } }

        func writeData(_ data: Data) throws {
            try handle.write(contentsOf: data)
        }

        func writeString(_ string: String) throws {
            guard let data = string.data(using: .utf8) else { return }
            try writeData(data)
        }

        func writeField(name: String, value: String) throws {
            try writeString("--\(boundary)\r\n")
            try writeString("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            try writeString("\(value)\r\n")
        }

        for tagID in fields.tagIDs {
            try writeField(name: "tags", value: String(tagID))
        }
        if let correspondentID = fields.correspondentID {
            try writeField(name: "correspondent", value: String(correspondentID))
        }
        if let documentTypeID = fields.documentTypeID {
            try writeField(name: "document_type", value: String(documentTypeID))
        }

        // The document itself. Quotes and CRLF in the filename would let a crafted name inject
        // extra multipart headers, so they are neutralised rather than escaped.
        try writeString("--\(boundary)\r\n")
        let safeFilename = fileURL.lastPathComponent
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "_")
            .replacingOccurrences(of: "\n", with: "_")
        try writeString("Content-Disposition: form-data; name=\"document\"; filename=\"\(safeFilename)\"\r\n")
        try writeString("Content-Type: \(try mimeType(for: fileURL))\r\n\r\n")

        let readHandle = try FileHandle(forReadingFrom: fileURL)
        defer { try? readHandle.close() }
        // 256 KB chunks, each inside its own autorelease pool so the copy does not grow with file size.
        let chunkSize = 262_144
        var reachedEnd = false
        while !reachedEnd {
            try autoreleasepool {
                guard let chunk = try readHandle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    reachedEnd = true
                    return
                }
                try writeData(chunk)
            }
        }

        try writeString("\r\n")
        try writeString("--\(boundary)--\r\n")
        try handle.close()
        handleClosed = true
    }
}
