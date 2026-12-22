import Foundation

/// A commit on GitHub: its SHA, message, date, author name, and web page.
public struct GitHubCommit: Codable, Hashable, Sendable {
    public var sha: String
    public var message: String
    public var date: Date?
    public var authorName: String?
    public var page: URL?

    public init(sha: String, message: String = "", date: Date? = nil, authorName: String? = nil, page: URL? = nil) {
        self.sha = sha
        self.message = message
        self.date = date
        self.authorName = authorName
        self.page = page
    }

    /// First 7 characters of `sha`.
    public var shortSHA: String { String(sha.prefix(7)) }

    /// The first non-empty line of `message`, trimmed.
    public var summary: String {
        message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true)
            .first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
    }

    /// Decodes a single commit from GitHub's `/commits/<ref>` JSON response.
    public static func decode(_ data: Data) throws -> GitHubCommit {
        try JSONDecoder().decode(APICommit.self, from: data).commitModel
    }

    /// Decodes a list of commits from GitHub's `/commits` JSON response.
    public static func decodeList(_ data: Data) throws -> [GitHubCommit] {
        try JSONDecoder().decode([APICommit].self, from: data).map(\.commitModel)
    }
}

/// A git tree returned by GitHub's `/git/trees/<sha>` API.
public struct GitHubTree: Codable, Hashable, Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        public var path: String
        /// `"blob"`, `"tree"`, or `"commit"`.
        public var type: String
        public var sha: String
        public var size: Int64?
        public var mode: String?

        public init(path: String, type: String, sha: String, size: Int64? = nil, mode: String? = nil) {
            self.path = path
            self.type = type
            self.sha = sha
            self.size = size
            self.mode = mode
        }
    }

    public var sha: String
    public var entries: [Entry]
    public var truncated: Bool

    public init(sha: String, entries: [Entry], truncated: Bool = false) {
        self.sha = sha
        self.entries = entries
        self.truncated = truncated
    }

    /// Decodes a tree from GitHub's `/git/trees/<sha>` JSON response.
    public static func decode(_ data: Data) throws -> GitHubTree {
        try JSONDecoder().decode(APITree.self, from: data).treeModel
    }
}

/// Lightweight typed helpers for GitHub repository APIs (commits and git trees), reusing DownloadKit's
/// retries, rate-limit handling, redirects, and `GITHUB_TOKEN` scoping.
public enum GitHubAPI {
    /// Fetches the latest commit on `branch` (or the repository's default branch when `branch` is nil or empty).
    public static func latestCommit(
        owner: String,
        repo: String,
        branch: String? = nil,
        token: String? = GitHubRelease.environmentToken,
        options: DownloadOptions = DownloadOptions()
    ) async throws -> GitHubCommit {
        if let branch, !branch.isEmpty {
            let url = GitHubRelease.url(owner, repo, "commits").appending(component: branch)
            let data = try await Download.data(for: GitHubRelease.request(url, token: token, options: options), options: options)
            do { return try GitHubCommit.decode(data) } catch { throw DownloadError.badResponse(url) }
        }
        var url = GitHubRelease.url(owner, repo, "commits")
        url.append(queryItems: [URLQueryItem(name: "per_page", value: "1")])
        let data = try await Download.data(for: GitHubRelease.request(url, token: token, options: options), options: options)
        let commits: [GitHubCommit]
        do { commits = try GitHubCommit.decodeList(data) } catch { throw DownloadError.badResponse(url) }
        guard let first = commits.first else { throw DownloadError.badResponse(url) }
        return first
    }

    /// Fetches the git tree for `sha` (a commit SHA, branch name, or tree SHA). Pass `recursive: true` (default)
    /// to list all nested files in one call.
    public static func tree(
        owner: String,
        repo: String,
        sha: String,
        recursive: Bool = true,
        token: String? = GitHubRelease.environmentToken,
        options: DownloadOptions = DownloadOptions()
    ) async throws -> GitHubTree {
        var url = GitHubRelease.url(owner, repo, "git/trees").appending(component: sha)
        if recursive {
            url.append(queryItems: [URLQueryItem(name: "recursive", value: "1")])
        }
        let data = try await Download.data(for: GitHubRelease.request(url, token: token, options: options), options: options)
        do { return try GitHubTree.decode(data) } catch { throw DownloadError.badResponse(url) }
    }
}

private struct APICommit: Decodable {
    struct Details: Decodable {
        struct Person: Decodable {
            var name: String?
            var date: String?
        }
        var message: String?
        var committer: Person?
        var author: Person?
    }

    var sha: String
    var html_url: URL?
    var commit: Details?

    var commitModel: GitHubCommit {
        let dateText = commit?.committer?.date ?? commit?.author?.date
        return GitHubCommit(
            sha: sha,
            message: commit?.message ?? "",
            date: GitHubRelease.date(dateText),
            authorName: commit?.author?.name ?? commit?.committer?.name,
            page: html_url
        )
    }
}

private struct APITree: Decodable {
    struct Entry: Decodable {
        var path: String
        var type: String
        var sha: String
        var size: Int64?
        var mode: String?
    }

    var sha: String
    var tree: [Entry]
    var truncated: Bool?

    var treeModel: GitHubTree {
        GitHubTree(
            sha: sha,
            entries: tree.map { GitHubTree.Entry(path: $0.path, type: $0.type, sha: $0.sha, size: $0.size, mode: $0.mode) },
            truncated: truncated ?? false
        )
    }
}
