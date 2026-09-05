//
//  File.swift
//  
//
//  Created by Wouter on 2/6/24.
//

import Foundation

/// A CSV iterator can lazily parse a CSV file. The whole file is not loaded into memory. Instead, it is parsed when the data is requested. If the data is not stored outside the iterator, the file can be parsed without using a lot of memory. The iterator can parse local and remote data.
public struct AsyncRawCSVIterator<Encoding: _UnicodeEncoding>: AsyncIteratorProtocol where Encoding.CodeUnit == UInt8 {
    public typealias Element = [String]
    #if os(Linux)
    var iterator: LinuxAsyncFileBytes.Iterator
    #else 
    var iterator: URL.AsyncBytes.AsyncIterator
    #endif 

    @usableFromInline
    var pieces: [String] = []

    /// A row read ahead of time while checking whether a blank line is trailing whitespace
    /// or an invalid row in the middle of the file. Consumed by the next call to `readLine()`.
    @usableFromInline
    var bufferedPieces: [String]?

    var bytes: [UInt8] = []

    public private(set) var headers: [String]?

    @usableFromInline
    var headerCount: Int?
    @usableFromInline
    let skipInvalidRows: Bool
    let delimiter: UInt8
    let escapeCharacter: UInt8
    let ignoreLeadingWhitespace: Bool
    private var isAtStartOfFile: Bool = true 

    /// Create a new CSV iterator for the given URL.
    /// - Parameters:
    ///   - url: The CSV source. On Linux, this MUST be a file URL (`URL.isFileURL`). On all other systems, this can be a URL to a local or remote file.
    ///   - as: The type to decode to.
    ///   - hasHeaders: Mark whether the CSV file has a header. If true, the header will be used to check if each row has a valid length. If false, the first row length will be used instead.
    ///   - skipInvalidRows: If enabled, no errors will be thrown for rows that have an incorrect amount of columns.
    ///   - delimiter: The delimiter used in the CSV file. By default, a comma ',' is used.
    ///   - escapeCharacter: The escape character used in the CSV file. By default, a double quote '"' is used.
    ///   - encoding: The encoding for the fields in the CSV. Before splitting the data into multiple fields, it is interpreted as being ASCII, following the CSV specification. Afterwards, fields are converted to strings with the specified encoding. By default, UTF8 is used.
    public init(
        url: URL,
        hasHeaders: Bool = true,
        skipInvalidRows: Bool = false,
        delimiter: Character = ",",
        escapeCharacter: Character = "\"",
        ignoreLeadingWhitespace: Bool = false,
        encoding: Encoding.Type = UTF8.self
    ) async throws {
        #if os(Linux)
        let iterator = try LinuxAsyncFileBytes(url: url, bufferSize: 64 * 1024).makeAsyncIterator()
        #else
        let iterator = url.resourceBytes.makeAsyncIterator()
        #endif 

        self.skipInvalidRows = skipInvalidRows
        self.iterator = iterator

        guard let delimiter = delimiter.asciiValue else {
            throw CSVError.invalidDelimiter
        }

        guard let escapeCharacter = escapeCharacter.asciiValue else {
            throw CSVError.invalidEscapeCharacter
        }

        self.delimiter = delimiter
        self.escapeCharacter = escapeCharacter
        self.ignoreLeadingWhitespace = ignoreLeadingWhitespace

        if hasHeaders {
            _ = try await readLine()
            self.headers = pieces
            let headerCount = pieces.count
            self.headerCount = headerCount
            pieces.reserveCapacity(headerCount)
        }
    }

    @inlinable
    public mutating func next() async throws -> Element? {
        guard try await readLine() else {
            return nil
        }

        if headerCount == nil {
            headerCount = pieces.count
        }

        guard pieces.count == headerCount else {
            // A blank line only counts as an invalid row if real content still follows it;
            // one made up entirely of trailing blank lines is treated as the end of the file.
            let invalidPieces = pieces
            if invalidPieces.count == 1, invalidPieces[0].isEmpty {
                guard let following = try await nextSignificantLine() else {
                    return nil
                }
                bufferedPieces = following
            }

            if skipInvalidRows {
                return try await next()
            } else {
                throw CSVError.invalidRow(pieces: invalidPieces)
            }
        }

        return pieces
    }

    /// Reads ahead, skipping over blank lines, to find the next line with content.
    /// Returns `nil` if only blank lines remain before the end of the file.
    @usableFromInline
    mutating func nextSignificantLine() async throws -> [String]? {
        while try await readLine() {
            if pieces.count == 1, pieces[0].isEmpty {
                continue
            }
            return pieces
        }
        return nil
    }

    @usableFromInline
    mutating func readLine() async throws -> Bool {
        if let bufferedPieces {
            pieces = bufferedPieces
            self.bufferedPieces = nil
            return true
        }

        var isEscaped = false
        var hasDelimeter = false

        var startIndex: Int = 0

        bytes.removeAll(keepingCapacity: true)
        pieces.removeAll(keepingCapacity: true)

        while let value = try await iterator.next() {
            switch value {

            case escapeCharacter: // double quotes
                startIndex = 1
                isEscaped.toggle()
                if isEscaped {
                    bytes.append(value)
                }

            case delimiter where !isEscaped: // comma
                hasDelimeter = true
                appendCurrentPiece(from: startIndex)
                bytes.removeAll(keepingCapacity: true)
                startIndex = 0


            case 10 where !isEscaped: // line feed
                appendCurrentPiece(from: startIndex)
                return true

            case 13 where !isEscaped: // carriage return
                _ = try await iterator.next()
                appendCurrentPiece(from: startIndex)
                return true

            case 32 where ignoreLeadingWhitespace && !isEscaped && bytes.isEmpty: // leading space 
                continue
            case 9 where ignoreLeadingWhitespace && !isEscaped && bytes.isEmpty: // leading tab
                continue 

            default:
                bytes.append(value)
            }
        }

        if !bytes.isEmpty || hasDelimeter {
            appendCurrentPiece(from: startIndex)
        }

        return !pieces.isEmpty
    }

    mutating private func appendCurrentPiece(from startIndex: Int) {
        var fieldBytes = bytes

        if isAtStartOfFile {
            isAtStartOfFile = false

            if fieldBytes.starts(with: [0xEF, 0xBB, 0xBF]) { //byte-order mark
                fieldBytes.removeFirst(3)
            }
        }

        fieldBytes = Array(fieldBytes[startIndex...])
        pieces.append(String(decoding: fieldBytes, as: Encoding.self))
    }
}

extension AsyncRawCSVIterator: AsyncSequence {
    @inlinable
    public func makeAsyncIterator() -> Self {
        self
    }
}
