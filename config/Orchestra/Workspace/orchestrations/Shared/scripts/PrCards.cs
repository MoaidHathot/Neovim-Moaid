#:property TargetFramework=net10.0
#:property PublishAot=false
#:package Microsoft.Data.Sqlite@10.0.15

// .NET file-based app. One JSON request on stdin, one JSON result on stdout.
// The SQLite schema, identity hashes, evidence tokens and dismissal receipts are persistent contracts.
using System.Globalization;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Microsoft.Data.Sqlite;
using static Wire;

try
{
    Console.InputEncoding = Console.OutputEncoding = new UTF8Encoding(false);
    Console.WriteLine(Run(Parse(Console.In.ReadToEnd()).AsObject()).ToJsonString(Options));
    return 0;
}
catch (Exception e) { Console.Error.WriteLine($"PR card delivery: {e.Message}"); return 1; }

static JsonNode Run(JsonObject req)
{
    string kind = Text(req, "kind");
    // Old registered dispatchers can resume after an upgrade. Only the author workflow
    // owns an informational discovery card; reviewer discovery must wait for findings.
    if (kind == "discovery" && !ArrayOf(req["pr"]?["reasons"]).Any(n => n?.ToString() == "authored"))
        return Flag(req, "preview") ? new JsonArray() : Node(new { delivered = 0, reason = "awaiting expert review" });
    var events = kind switch
    {
        "flush" => [],
        "health" => Rows(req["prs"]).Select(p => Cards.Event(kind, p, null)).ToArray(),
        _ => new[] { Cards.Event(kind, req["pr"]!.AsObject(), req["report"] as JsonObject) }
    };
    if (Flag(req, "preview") && kind == "pending") return new JsonArray(); // migration never creates a card
    if (Flag(req, "preview"))
        return Node(events.Select(e => Cards.Compose(e, null, "ado-pr-" + Text(e, "key"))));
    var root = Environment.GetEnvironmentVariable("ORCHESTRA_PR_CARD_STATE") ??
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Orchestra", "pr-cards");
    using var view = new View();
    using var queue = new Outbox(root, view);
    foreach (var ev in events)
        queue.Stage(ev);
    return kind == "flush" || events.Length > 0 ? queue.Flush(events.Length == 1 ? Text(events[0], "key") : null) : Node(new
    {
        delivered = 0
    });
}

static class Wire
{
    public static readonly JsonSerializerOptions Options = new() { MaxDepth = 192 };
    public static JsonNode Parse(string json) => JsonNode.Parse(json, documentOptions: new JsonDocumentOptions { MaxDepth = 192 }) ?? throw new FormatException("Missing JSON document");
    public static JsonNode Node<T>(T value) => JsonSerializer.SerializeToNode(value, Options)!;
    public static string Text(JsonNode? obj, string key, string fallback = "") => obj?[key]?.ToString() ?? fallback;
    public static bool Flag(JsonNode? obj, string key) => obj?[key]?.GetValue<bool>() == true;
    public static JsonArray ArrayOf(JsonNode? node) => node as JsonArray ?? new();
    public static IEnumerable<JsonObject> Rows(JsonNode? node) => ArrayOf(node).OfType<JsonObject>();
    public static IEnumerable<JsonObject> Walk(JsonNode? node)
    {
        if (node is JsonObject obj)
        {
            yield return obj;
            foreach (var (_, v) in obj)
            foreach (var child in Walk(v))
                yield return child;
        }
        if (node is JsonArray arr)
        foreach (var v in arr)
        foreach (var child in Walk(v))
            yield return child;
    }
    public static JsonObject Fields(JsonNode obj, params string[] fields)
    {
        var copy = new JsonObject();
        foreach (string k in fields)
        if (obj.AsObject().ContainsKey(k))
            copy[k] = obj[k]?.DeepClone();
        return copy;
    }
    public static double Timestamp(string text) => (DateTimeOffset.Parse(text, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal) - DateTimeOffset.UnixEpoch).TotalSeconds;
    // Match the original sorted, unescaped-Unicode, compact JSON digests. STJ's default
    // encoder escapes e.g. '<' and surrogate pairs, which would spuriously resurface dismissed PRs.
    public static string Hash(JsonNode? value)
    {
        var s = new StringBuilder();
        void Quoted(string v)
        {
            s.Append('"');
            foreach (char c in v)
                s.Append(c switch
                {
                    '"' => "\\\"",
                    '\\' => "\\\\",
                    '\b' => "\\b",
                    '\f' => "\\f",
                    '\n' => "\\n",
                    '\r' => "\\r",
                    '\t' => "\\t",
                    < ' ' => "\\u" + ((int)c).ToString("x4"),
                    _ => c.ToString()
                });
            s.Append('"');
        }
        void Write(JsonNode? v)
        {
            if (v is JsonObject o)
            {
                s.Append('{');
                bool comma = false;
                foreach (var (k, n) in o.OrderBy(x => x.Key, StringComparer.Ordinal))
                {
                    if (comma)
                        s.Append(',');
                    Quoted(k);
                    s.Append(':');
                    Write(n);
                    comma = true;
                }
                s.Append('}');
            }
            else if (v is JsonArray a)
            {
                s.Append('[');
                for (int i = 0; i < a.Count; i++)
                {
                    if (i > 0)
                        s.Append(',');
                    Write(a[i]);
                }
                s.Append(']');
            }
            else if (v?.GetValueKind() == JsonValueKind.String)
                Quoted(v.GetValue<string>());
            else
                s.Append(v?.ToJsonString(Options) ?? "null");
        }
        Write(value);
        return Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(s.ToString())));
    }
}

sealed record PrAddress(string Org, string Project, string Repo, int Number)
{
    public string Key => Hash(Node(new object[] { Org, Number }))[..32];
    public string Web(string repo) => $"https://dev.azure.com/{Uri.EscapeDataString(Org)}/{Uri.EscapeDataString(Project)}/_git/{Uri.EscapeDataString(repo)}/pullrequest/{Number}";
    public static PrAddress? Read(string url)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var u) || u.Scheme != "https" || u.Port != 443 || u.UserInfo.Length > 0)
            return null;
        // Capture original path, not Uri's normalized path; reject encoded slash/dot segments.
        var m = Regex.Match(url.Trim(), @"^https://[^/?#]+/([^?#]+)", RegexOptions.IgnoreCase);
        var parts = m.Groups[1].Value.TrimEnd('/').Split('/').Select(Uri.UnescapeDataString).ToList();
        string org;
        if (u.Host.Equals("dev.azure.com", StringComparison.OrdinalIgnoreCase) && parts.Count > 0)
        {
            org = parts[0];
            parts.RemoveAt(0);
        }
        else if (Regex.IsMatch(u.Host, @"^[a-z0-9-]+\.visualstudio\.com$", RegexOptions.IgnoreCase))
        {
            org = u.Host.Split('.')[0];
            if (parts.Count > 0 && parts[0].Equals("DefaultCollection", StringComparison.OrdinalIgnoreCase))
                parts.RemoveAt(0);
        }
        else
            return null;
        if (parts.Count != 5 || !parts[1].Equals("_git", StringComparison.OrdinalIgnoreCase) || !parts[3].Equals("pullrequest", StringComparison.OrdinalIgnoreCase) || !int.TryParse(parts[4], NumberStyles.None, CultureInfo.InvariantCulture, out int n) || n <= 0)
            return null;
        if (new[] { org, parts[0], parts[2] }.Any(v => v is "" or "." or ".." || v.Any(c => char.IsControl(c) || "/\\?#".Contains(c))))
            return null;
        return new(org.ToLowerInvariant(), parts[0].ToLowerInvariant(), parts[2].ToLowerInvariant(), n);
    }
}

static class Cards
{
    static readonly Dictionary<string, string> Labels = new() { ["discovery"] = "Tracking and mentions", ["health"] = "Author status", ["review"] = "Code review", ["response"] = "Comment responses" };
    static readonly string[] Levels = ["low", "medium", "high", "critical"];
    const string Prefix = "orchestra-pr-";
    public static string? ReportType(string kind) => kind switch { "review" => "pr-review-summary", "response" => "pr-comment-response", _ => null };
    public static JsonObject Event(string kind, JsonObject pr, JsonObject? report)
    {
        var addr = PrAddress.Read(Text(pr, "prUrl", Text(pr, "webUrl", Text(pr, "url")))) ?? throw new FormatException("Invalid Azure Repos PR URL");
        var repo = Text(pr, "repository", addr.Repo);
        var url = addr.Web(repo);
        var title = Text(pr, "title", Text(pr, "prTitle", $"PR #{addr.Number}"));
        var observed = Text(pr, "observedAt", Text(pr, "classifiedAt", DateTimeOffset.UtcNow.ToString("O")));
        _ = Timestamp(observed);
        var token = Text(pr, "eventToken");
        if (kind == "pending")
        {
            // Only reclassify an existing legacy tracking-only entry. Pending work is never a review.
            token = "pending:" + Text(pr, "lastMergeSourceCommitId");
            report = Node(new { title, subtitle = "Full review pending · " + repo }).AsObject();
        }
        else if (kind == "discovery")
        {
            if (token.Length == 0)
                throw new FormatException("Missing discovery evidence token");
            var reasons = ArrayOf(pr["reasons"]).Select(n => n!.ToString()).ToArray();
            var pairs = new Dictionary<string, string>
            {
                ["Repository"] = repo,
                ["Included because"] = string.Join(", ", reasons),
                ["Author"] = Text(pr, "createdBy"),
                ["Draft"] = Flag(pr, "isDraft") ? "Yes" : "No",
                ["Source commit"] = Text(pr, "lastMergeSourceCommitId") is { Length: > 0 } c ? c : "(pending)",
                ["Local checkout"] = Text(pr, "repoPath").Length > 0 ? "Available" : "Waiting for a matching dedicated PowerReview clone"
            };
            var content = new JsonArray(Node(new
            {
                type = "keyValue",
                label = "Tracking",
                pairs
            }));
            foreach (var mention in Rows(pr["mentions"]))
            {
                var thread = (int)mention["threadId"]!;
                var comment = (int)mention["commentId"]!;
                content.Add(Node(new
                {
                    type = "link",
                    label = $"Mention in thread {thread}, comment {comment}",
                    url = $"{url}?discussionId={thread}&commentId={comment}"
                }));
            }
            report = Node(new
            {
                title,
                severity = "medium",
                content,
                actions = new JsonArray(),
                tags = new[] { "pr-tracking" }
            }).AsObject();
        }
        else if (kind == "health")
        {
            var state = Text(pr, "state");
            token = Hash(Node(new object?[] { state, pr["sourceCommit"], pr["isDraft"] }));
            var severity = state is "merge-conflict" or "needs-my-response" or "failing-build" or "blocked-on-reviewers" ? "high" : "low";
            report = Node(new
            {
                title,
                severity,
                tags = new[] { "my-prs" },
                actions = new JsonArray(),
                content = new[] { new { type = "keyValue", label = "Author status", pairs = new { State = state, Reason = Text(pr, "reason") } } }
            }).AsObject();
        }
        else if (ReportType(kind) is string type)
        {
            if (report == null || Text(report, "type") != type || ArrayOf(report["content"]).Count == 0)
                throw new FormatException("Invalid or empty PR report");
            if (token.Length == 0)
                token = Hash(Node(new object?[] { pr["iterationId"], pr["sourceCommit"] ?? pr["lastMergeSourceCommitId"], pr["reviewEvents"], pr["commentEvents"] }));
        }
        else
            throw new FormatException("Unknown PR card component");
        return Node(new
        {
            key = addr.Key,
            url,
            number = addr.Number,
            repo,
            kind,
            token,
            observed,
            restoreOnlyIfActive = Flag(pr,"restoreOnlyIfActive"),
            commit = pr["lastMergeSourceCommitId"] ?? pr["sourceCommit"],
            subject = title,
            part = Fields(report, "content", "actions", "title", "subtitle", "severity", "tags")
        }).AsObject();
    }
    static void CopyEdit(JsonObject target, JsonObject source)
    {
        if (!Flag(target, "editable") || source["edited"] == null)
            return;
        foreach (var k in new[] { "edited", "body" })
        if (source.ContainsKey(k))
            target[k] = source[k]?.DeepClone();
    }
    public static JsonObject Compose(JsonObject ev, JsonObject? old, string id)
    {
        old ??= new();
        var kind = Text(ev, "kind");
        var part = ev["part"]!;
        var blocks = ArrayOf(old["content"]?.DeepClone());
        var label = Prefix + kind;
        var sec = Node(new
        {
            type = "section",
            title = Labels[kind],
            id = label,
            badge = Text(part, "severity", "medium"),
            content = part["content"],
            actions = ArrayOf(part["actions"])
        }).AsObject();
        var edited = Walk(blocks).Where(b => Flag(b, "editable") && b["edited"] != null && b["id"] != null).ToLookup(b => Text(b, "id"));
        foreach (var b in Walk(sec))
        if (edited[Text(b, "id")].LastOrDefault() is { } edit)
            CopyEdit(b, edit);
        var list = Rows(blocks).Where(b => Text(b, "id") != label && Text(b, "id") != Prefix + "link").ToList();
        var legacy = Text(old, "type") switch
        {
            "pr-review-summary" => "review",
            "pr-comment-response" => "response",
            _ => null
        };
        var actions = ArrayOf(old["actions"]);
        if (legacy == kind)
        {
            list = [.. Rows(sec["content"]), .. list.Where(b => Text(b, "id").StartsWith(Prefix))];
            actions = ArrayOf(sec["actions"]);
        }
        else if (old.Count == 0 && ReportType(kind) != null)
        {
            // First publish a native review/response template with its required top-level blocks.
            list = Rows(sec["content"]).ToList();
            actions = ArrayOf(sec["actions"]);
        }
        else list.Add(sec);
        list.Add(Node(new
        {
            type = "link",
            id = Prefix + "link",
            label = "Open pull request",
            url = Text(ev, "url")
        }).AsObject());
        if (legacy == null)
        {
            var order = new[] { "review", "response", "health", "discovery", "link" }.Select(k => Prefix + k).ToList();
            list = list.OrderBy(b => order.IndexOf(Text(b, "id"))).ToList();
        }
        var ranks = list.Select(b => Text(b, "badge")).Append(Text(part, "severity", "medium")).ToList();
        if (legacy != null && legacy != kind)
            ranks.Add(Text(old, "severity", "medium"));
        var severity = Levels.LastOrDefault(ranks.Contains) ?? "medium";
        var repo = Text(ev, "repo");
        var tag = "ado-pr-" + Text(ev, "key");
        var tags = ArrayOf(old["tags"]).Concat(ArrayOf(part["tags"])).Select(t => t!.ToString()).Concat(["PR", repo, tag]).Distinct(StringComparer.Ordinal)
            .Where(t => kind != "review" || t != "review-pending")
            .Where(t => !t.Equals("zts", StringComparison.OrdinalIgnoreCase) || repo.Equals("zts", StringComparison.OrdinalIgnoreCase)).Order(StringComparer.Ordinal);
        return Node(new
        {
            id,
            type = Text(old, "type", Cards.ReportType(kind) ?? "pr-tracking"),
            source = Text(old, "source", "orchestra-pr"),
            title = $"PR #{ev["number"]} · {ev["subject"]}",
            subtitle = Text(part, "subtitle", Text(old, "subtitle", repo)),
            severity,
            icon = "git-pull-request",
            tags,
            content = list,
            actions,
            groupId = tag
        }).AsObject();
    }
    public static void Merge(JsonObject payload, JsonObject older)
    {
        var blocks = payload["content"]!.AsArray();
        var marker = Prefix + "earlier-" + Hash(older["id"])[..16];
        if (Rows(blocks).Any(b => Text(b, "id") == marker))
            return;
        var known = Walk(blocks).Where(b => b["id"] != null).ToLookup(b => Text(b, "id"));
        var content = ArrayOf(older["content"]?.DeepClone());
        foreach (var b in Walk(content).ToArray())
        if (known[Text(b, "id")].LastOrDefault() is { } target)
        {
            if (target["edited"] == null)
                CopyEdit(target, b);
            foreach (var k in new[] { "id", "editable", "edited" })
                b.Remove(k);
        }
        blocks.Add(Node(new
        {
            id = marker,
            type = "section",
            title = "Earlier active PR report",
            defaultCollapsed = true,
            content,
            actions = ArrayOf(older["actions"])
        }));
    }
}

sealed class InvalidReport(string reason) : Exception(reason);

sealed class View : IDisposable
{
    readonly HttpClient client;
    public View()
    {
        var cfg = Path.Combine(Environment.GetEnvironmentVariable("XDG_CONFIG_HOME") ?? "", "ActionView", "actionview.json");
        var url = Environment.GetEnvironmentVariable("ORCHESTRA_PR_ACTIONVIEW_URL") ?? (File.Exists(cfg) ? Text(Parse(File.ReadAllText(cfg)), "listenUrl", "http://localhost:5180") : "http://localhost:5180");
        var uri = new Uri(url);
        if (!uri.IsLoopback || uri.Scheme is not ("http" or "https") || uri.UserInfo.Length != 0)
            throw new ArgumentException("Expected local ActionView endpoint");
        client = new(new HttpClientHandler { AllowAutoRedirect = false, UseProxy = false })
        {
            BaseAddress = uri,
            Timeout = TimeSpan.FromSeconds(7)
        };
    }
    public void Dispose() => client.Dispose();
    JsonNode? Request(string path, HttpMethod? method = null, JsonNode? data = null, bool missing = false)
    {
        using var r = new HttpRequestMessage(method ?? HttpMethod.Get, path);
        if (data != null)
            r.Content = new StringContent(data.ToJsonString(Options), Encoding.UTF8, "application/json");
        using var response = client.Send(r);
        if (missing && response.StatusCode == HttpStatusCode.NotFound)
            return null;
        if (response.StatusCode is HttpStatusCode.BadRequest or HttpStatusCode.UnprocessableEntity)
            throw new InvalidReport($"ActionView rejected {r.Method} {path} ({(int)response.StatusCode})");
        response.EnsureSuccessStatusCode();
        var body = response.Content.ReadAsStringAsync().GetAwaiter().GetResult();
        return string.IsNullOrWhiteSpace(body) ? null : Parse(body);
    }
    public JsonObject? Active(string id)
    {
        string path = $"/api/entries/{Uri.EscapeDataString(id)}/revisions";
        var rev = Rows(Request(path, missing: true)).FirstOrDefault();
        return rev == null ? null : Request(path + "/" + rev["number"], missing: true)?.AsObject();
    }
    public List<JsonObject> Legacy(PrAddress addr)
    {
        var tag = "ado-pr-" + addr.Key;
        var found = Rows(Request("/api/entries?tags=" + tag)).ToList();
        foreach (var type in new[] { "pr-review-summary", "pr-comment-response" })
        foreach (var e in Rows(Request("/api/entries?type=" + type)))
            if (Walk(e["content"]).Any(b => Text(b, "type") == "link" && PrAddress.Read(Text(b, "url")) is { } other && other.Org == addr.Org && other.Number == addr.Number))
                found.Add(e);
        return found.DistinctBy(e => Text(e, "id")).OrderByDescending(e => ArrayOf(e["tags"]).Any(t => t?.ToString() == tag)).ThenByDescending(e => Text(e, "receivedAt"), StringComparer.Ordinal).ToList();
    }
    public JsonObject? Archive(string id) => Request("/api/history/" + Uri.EscapeDataString(id), missing: true)?.AsObject();
    public void ReclassifyPlaceholder(string id, JsonNode ev)
    {
        var entry = Active(id);
        if (entry == null || Text(entry, "type") != "pr-tracking" || Text(entry,"source") != "orchestra-pr") return;
        var blocks = Rows(entry["content"]).ToList();
        if (!blocks.Any(b => Text(b,"id") == "orchestra-pr-discovery") || blocks.Any(b => Text(b,"id") is not ("orchestra-pr-discovery" or "orchestra-pr-link"))) return;
        var tags = ArrayOf(entry["tags"]).Select(t => t!.ToString()).Where(t => t != "code-review").Append("review-pending").Distinct();
        // Under the same per-PR lock as delivery; update just two fields, keep ID, pin, edits and history. No POST.
        Request("/api/entries/" + Uri.EscapeDataString(id), HttpMethod.Put, Node(new { tags, subtitle = Text(ev["part"],"subtitle") }), true);
    }
    public void Retire(string id) => Request($"/api/entries/{Uri.EscapeDataString(id)}/dismiss", HttpMethod.Post, missing: true);
    public void Validate(JsonObject ev)
    {
        if (Cards.ReportType(Text(ev, "kind")) is not { } type)
            return;
        var part = ev["part"]!.DeepClone();
        part["type"] = type;
        part["source"] = "orchestra-pr";
        var report = Request("/api/entries/validate?strict=true", HttpMethod.Post, part);
        if (!Flag(report, "ok"))
            throw new InvalidReport("Invalid PR report: " + string.Join(", ", Rows(report?["errors"]).Concat(Rows(report?["warnings"])).Select(e => Text(e, "path"))));
    }
    public void Write(JsonObject payload, bool active)
    {
        if (!active)
        {
            Request("/api/entries", HttpMethod.Post, payload);
            return;
        }
        if (Request("/api/entries/" + Uri.EscapeDataString(Text(payload, "id")), HttpMethod.Put, Fields(payload, "title", "subtitle", "severity", "content", "actions", "tags"), true) == null)
            throw new IOException("Card dismissed during refresh; reconcile on retry");
    }
}

sealed class Outbox : IDisposable
{
    readonly string root; readonly SqliteConnection db; readonly View view;
    public Outbox(string root, View view)
    {
        this.root = root;
        this.view = view;
        Directory.CreateDirectory(root);
        db = new(new SqliteConnectionStringBuilder { DataSource = Path.Combine(root, "delivery.sqlite3"), DefaultTimeout = 20, Pooling = false }.ToString());
        db.Open();
        Exec("""
            CREATE TABLE IF NOT EXISTS delivery(seq INTEGER PRIMARY KEY, k TEXT, body TEXT);
            CREATE INDEX IF NOT EXISTS delivery_k ON delivery(k,seq);
            CREATE TABLE IF NOT EXISTS head(k TEXT PRIMARY KEY, data TEXT);
            CREATE TABLE IF NOT EXISTS rejected(seq INTEGER PRIMARY KEY, k TEXT, body TEXT, reason TEXT);
            """);
    }
    public void Dispose() => db.Dispose();
    SqliteCommand Command(string sql, params object[] values)
    {
        var c = db.CreateCommand();
        c.CommandText = sql;
        for (int i = 0; i < values.Length; i++)
            c.Parameters.AddWithValue("@p" + i, values[i]);
        return c;
    }
    void Exec(string sql, params object[] values)
    {
        using var c = Command(sql, values);
        c.ExecuteNonQuery();
    }
    object? Scalar(string sql, params object[] values)
    {
        using var c = Command(sql, values);
        return c.ExecuteScalar();
    }
    List<T> Select<T>(string sql, Func<SqliteDataReader, T> map, params object[] values)
    {
        using var c = Command(sql, values);
        using var r = c.ExecuteReader();
        List<T> rows = [];
        while (r.Read())
            rows.Add(map(r));
        return rows;
    }
    public void Stage(JsonObject ev) => Exec("INSERT INTO delivery(k,body) VALUES(@p0,@p1)", Text(ev, "key"), ev.ToJsonString(Options));
    void Save(string k, JsonObject head, long? seq = null)
    {
        using var tx = db.BeginTransaction();
        Exec("INSERT OR REPLACE INTO head(k,data) VALUES(@p0,@p1)", k, head.ToJsonString(Options));
        if (seq.HasValue)
            Exec("DELETE FROM delivery WHERE seq=@p0", seq.Value);
        tx.Commit();
    }
    void FinishMerge(string k, JsonObject h)
    {
        foreach (var id in ArrayOf(h["merged"]).Select(n => n!.ToString()).ToArray())
        {
            view.Retire(id);
            h["merged"]!.AsArray().RemoveAt(0);
            Save(k, h);
        }
    }
    void Apply(long seq, JsonObject ev)
    {
        // Pre-upgrade SQLite outbox rows predate the producer guard above. Drop only
        // those legacy reviewer-discovery messages; do not touch the card or its receipt.
        if (Text(ev, "kind") == "discovery" && ArrayOf(ev["part"]?["tags"]).Any(t => t?.ToString() == "code-review"))
        {
            Exec("DELETE FROM delivery WHERE seq=@p0", seq);
            return;
        }
        var k = Text(ev, "key");
        var stored = Scalar("SELECT data FROM head WHERE k=@p0", k) as string;
        var h = stored == null ? Node(new
        {
            id = "ado-pr-" + k,
            gen = 0,
            last = new JsonObject(),
            floor = 0d
        }).AsObject() : Parse(stored).AsObject();
        FinishMerge(k, h);
        var kind = Text(ev, "kind");
        var at = Timestamp(Text(ev, "observed"));
        var all = h["last"]!.AsObject();
        if (kind == "pending")
        {
            view.ReclassifyPlaceholder(Text(h, "id"), ev);
            // A pending marker isn't a delivery receipt. If the card doesn't exist, leave
            // first-contact/adoption logic intact for the actual review.
            Exec("DELETE FROM delivery WHERE seq=@p0", seq);
            return;
        }
        var last = all[kind];
        var floor = (double)h["floor"]!;
        var sig = Hash(Node(new object?[] { ev["token"], ev["part"], ev["subject"] }));
        var token = Text(ev, "token");
        var lastAt = (double?)last?["at"] ?? 0;
        if (at < floor || at < lastAt || sig == Text(last, "sig"))
        {
            Save(k, h, seq);
            return;
        }
        var receipt = Node(new
        {
            at,
            token,
            sig,
            commit = ev["commit"]
        });
        if (stored == null)
        {
            var found = view.Legacy(PrAddress.Read(Text(ev, "url"))!);
            if (found.Count > 0)
            {
                var id = Text(found[0], "id");
                h["id"] = id;
                h["duplicates"] = Node(found.Skip(1).Select(e => Text(e, "id")));
                var prefix = "ado-pr-" + k + "-";
                if (id.StartsWith(prefix) && int.TryParse(id[prefix.Length..], out var gen))
                    h["gen"] = gen;
            }
            Save(k, h); // A lost create acknowledgement must retry using the same id.
        }
        var entry = view.Active(Text(h, "id"));
        if(entry == null && Flag(ev,"restoreOnlyIfActive")) { Save(k,h,seq); return; }
        view.Validate(ev);
        if (entry == null && view.Archive(Text(h, "id")) is { } archived)
        {
            floor = Math.Max(floor, Timestamp(Text(archived["outcome"], "timestamp")));
            h["floor"] = floor;
            bool known = all.Any(pair => Text(pair.Value, "token") == token);
            bool baseline = kind == "health" && last == null && JsonNode.DeepEquals(ev["commit"], all["discovery"]?["commit"]);
            if (at <= floor || known || baseline)
            {
                if (at >= lastAt)
                    all[kind] = receipt;
                Save(k, h, seq);
                return;
            }
            int gen = (int)h["gen"]! + 1;
            h["gen"] = gen;
            h["id"] = $"ado-pr-{k}-{gen}";
            Save(k, h);
        }
        var payload = Cards.Compose(ev, entry, Text(h, "id"));
        foreach (var dup in ArrayOf(h["duplicates"]))
        if (view.Active(dup!.ToString()) is { } older)
            Cards.Merge(payload, older);
        view.Write(payload, entry != null);
        all[kind] = receipt;
        if (ArrayOf(h["duplicates"]).Count > 0)
        {
            h["merged"] = h["duplicates"]!.DeepClone();
            h.Remove("duplicates");
            Save(k, h);
            FinishMerge(k, h);
        }
        Save(k, h, seq);
    }
    public JsonNode Flush(string? key, int limit = 150)
    {
        List<string> keys = key != null ? [key] : Select("SELECT k FROM delivery GROUP BY k ORDER BY min(seq) LIMIT @p0", r => r.GetString(0), limit);
        int done = 0, busy = 0;
        List<string> errors = [];
        foreach (string k in keys)
        {
            if (!Regex.IsMatch(k, "^[0-9a-f]{32}$"))
                throw new FormatException("Invalid PR key in outbox");
            FileStream held;
            try
            {
                held = new FileStream(Path.Combine(root, k + ".lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
            }
            catch (IOException e) when ((e.HResult & 0xffff) is 32 or 33 or 11) { busy++; continue; }
            using (held)
            foreach (var (seq, body) in Select("SELECT seq,body FROM delivery WHERE k=@p0 ORDER BY seq LIMIT @p1", r => (r.GetInt64(0), r.GetString(1)), k, limit - done))
            {
                try
                {
                    Apply(seq, Parse(body).AsObject());
                }
                catch (InvalidReport e) { using var tx = db.BeginTransaction(); Exec("INSERT OR REPLACE INTO rejected VALUES(@p0,@p1,@p2,@p3)", seq, k, body, e.Message); Exec("DELETE FROM delivery WHERE seq=@p0", seq); tx.Commit(); errors.Add(e.Message); }
                catch (Exception e) when (e is HttpRequestException { StatusCode: null } or TaskCanceledException) { return Node(new { delivered = done, queued = true, reason = "ActionView offline; saved for redelivery" }); }
                done++;
            }
            if (done >= limit)
                break;
        }
        if (errors.Count > 0)
            throw new InvalidReport(string.Join("; ", errors));
        return Node(new
        {
            delivered = done,
            busy,
            remaining = Convert.ToInt64(Scalar("SELECT count(*) FROM delivery"))
        });
    }
}
