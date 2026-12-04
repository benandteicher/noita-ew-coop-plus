// Co-op+ standalone backup utility. Project MIT / Apache-2.0 licensing.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

namespace CoopPlusBackup {
    public sealed class Source { public string name; public string path; public bool directory; }
    public sealed class Entry { public string path; public long size; public string sha256; public long modifiedUtc; public bool directory; public bool absent; }
    public sealed class Plan {
        public string launcher; public string game; public string profile; public string settings; public string state; public string release;
        public string role = "unspecified; nonempty state does not establish host health";
        public bool emptyProxyState; public bool clientConfirmed; public bool neverInitialized;
        public List<Source> sources = new List<Source>();
        public List<Source> absentSources = new List<Source>();
    }
    public sealed class Manifest {
        public int schema = 1; public string utilityVersion = "0.1.2"; public string createdUtc; public string verification;
        public string recovery = "File copy verified; game Continue not tested by this program.";
        public Plan selection; public Entry[] files;
    }
    internal sealed class BackupWork {
        private const int CheckIntervalMs = 250;
        private const int ProgressIntervalMs = 300;
        private readonly Stopwatch elapsed = Stopwatch.StartNew();
        private readonly CancellationToken cancellation;
        private readonly Action checkStopped;
        private readonly Action<string> status;
        private long nextCheck, nextReport, bytes, totalBytes;
        private int files, totalFiles;
        private string phase;
        internal readonly byte[] Buffer = new byte[128 * 1024];

        internal BackupWork(CancellationToken cancellation, Action checkStopped, Action<string> status) {
            this.cancellation = cancellation;
            this.checkStopped = checkStopped;
            this.status = status;
        }
        internal void Check() {
            cancellation.ThrowIfCancellationRequested();
            if (elapsed.ElapsedMilliseconds >= nextCheck) CheckNow();
        }
        internal void CheckNow() {
            cancellation.ThrowIfCancellationRequested();
            if (checkStopped != null) checkStopped();
            nextCheck = elapsed.ElapsedMilliseconds + CheckIntervalMs;
        }
        internal void Begin(string name, IEnumerable<Entry> entries) {
            CheckNow();
            phase = name;
            files = 0;
            bytes = 0;
            totalFiles = 0;
            totalBytes = 0;
            foreach (var entry in entries) {
                if (entry == null || entry.absent || entry.directory) continue;
                totalFiles++;
                totalBytes = checked(totalBytes + entry.size);
            }
            Report();
        }
        internal void AddBytes(int count) {
            bytes += count;
            if (elapsed.ElapsedMilliseconds >= nextReport) Report();
        }
        internal void FileDone() {
            files++;
            if (elapsed.ElapsedMilliseconds >= nextReport) Report();
        }
        internal void End() {
            CheckNow();
            Report();
        }
        private void Report() {
            if (status != null) status(String.Format(CultureInfo.InvariantCulture,
                "Backup {0} — {1:N0}/{2:N0} files, {3:N0}/{4:N0} bytes", phase, files, totalFiles, bytes, totalBytes));
            nextReport = elapsed.ElapsedMilliseconds + ProgressIntervalMs;
        }
    }
    public static class BackupEngine {
        public static readonly JavaScriptSerializer Json = new JavaScriptSerializer { MaxJsonLength = 64 * 1024 * 1024 };
        // Injection is accessible only to a source-linked test harness, never command-line switches.
        internal static Action<string> Fault = null;
        internal static Action BusyCheck = CheckNotRunning;
        internal static Func<string,long> FreeBytes = path => new DriveInfo(Path.GetPathRoot(path)).AvailableFreeSpace;
        public static string Canon(string path) {
            if (String.IsNullOrWhiteSpace(path)) throw new IOException("A selected path is missing or is not absolute: " + path);
            string windows=path.Replace('/','\\');
            bool drive=windows.Length>=3 && Char.IsLetter(windows[0]) && windows[1]==':' && windows[2]=='\\';
            bool unc=windows.StartsWith("\\\\",StringComparison.Ordinal) && !windows.StartsWith("\\\\?\\",StringComparison.Ordinal) && !windows.StartsWith("\\\\.\\",StringComparison.Ordinal) && windows.Substring(2).Split(new[]{'\\'},StringSplitOptions.RemoveEmptyEntries).Length>=2;
            if(!drive && !unc)throw new IOException("A selected path is missing or is not fully absolute: " + path);
            string full=Path.GetFullPath(windows);
            return full.Length>Path.GetPathRoot(full).Length ? full.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) : full;
        }
        public static bool Within(string path, string parent) {
            string prefix=parent.EndsWith(Path.DirectorySeparatorChar.ToString(),StringComparison.Ordinal)?parent:parent+Path.DirectorySeparatorChar;
            return String.Equals(path,parent,StringComparison.OrdinalIgnoreCase) || path.StartsWith(prefix,StringComparison.OrdinalIgnoreCase);
        }
        public static void NoLinks(string path) {
            for (string p = Path.GetFullPath(path); p != null; p = Path.GetDirectoryName(p)) {
                FileAttributes attributes;
                try { attributes = File.GetAttributes(p); }
                catch (FileNotFoundException) { continue; }
                catch (DirectoryNotFoundException) { continue; }
                RejectLink(p, attributes);
            }
        }
        internal static void RejectLink(string path, FileAttributes attributes) {
            if ((attributes & FileAttributes.ReparsePoint) != 0)
                throw new IOException("Linked folders/files are not supported: " + path);
        }
        static string Text(string path) {
            NoLinks(path);
            using (var f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read)) {
                if (f.Length > 8*1024*1024) throw new IOException("Selection metadata is too large: " + path);
                using (var r = new StreamReader(f, new UTF8Encoding(false,true), true)) return r.ReadToEnd();
            }
        }
        static string Required(Dictionary<string,object> d,string key) {
            object v; if (!d.TryGetValue(key,out v) || !(v is string) || String.IsNullOrWhiteSpace((string)v)) throw new IOException("coopplus.json is missing " + key + ".");
            return Canon((string)v);
        }
        static Dictionary<string,object> Config(string text) {
            // JavaScriptSerializer otherwise silently accepts duplicate JSON fields.
            var names=new HashSet<string>(StringComparer.Ordinal); int depth=0;
            for(int i=0;i<text.Length;i++) {
                char ch=text[i];
                if(ch=='"') {
                    int begin=i; bool escaped=false;
                    while(++i<text.Length) { if(escaped){escaped=false;continue;} if(text[i]=='\\'){escaped=true;continue;} if(text[i]=='"')break; }
                    if(i>=text.Length)throw new IOException("Invalid coopplus.json string.");
                    int next=i+1;while(next<text.Length && Char.IsWhiteSpace(text[next]))next++;
                    if(depth==1 && next<text.Length && text[next]==':') {
                        string key=Json.Deserialize<string>(text.Substring(begin,i-begin+1));
                        if(!names.Add(key))throw new IOException("Ambiguous duplicate coopplus.json field: "+key);
                    }
                } else if(ch=='{' || ch=='[') depth++;
                else if(ch=='}' || ch==']')depth--;
            }
            return Json.Deserialize<Dictionary<string,object>>(text);
        }
        public static Plan Discover(string root) { return Discover(root,false); }
        public static Plan Discover(string root,bool confirmedJoiningClient) {
            root = Canon(root); NoLinks(root);
            if (!File.Exists(Path.Combine(root,"CoopPlus.exe"))) throw new IOException("Select the folder containing CoopPlus.exe and coopplus.json.");
            var c = Config(Text(Path.Combine(root,"coopplus.json")));
            object schema;
            if (c == null || !c.TryGetValue("schema",out schema) || Convert.ToInt32(schema) != 1) throw new IOException("Unsupported coopplus.json format.");
            var p = new Plan { launcher=root, game=Required(c,"gameDir"), settings=Required(c,"settingsPath"), state=Required(c,"saveStatePath") };
            p.profile = Canon(RonSelection.Profile(Text(p.settings)));
            // A portable game profile alongside the executable is ambiguous unless RON selects it.
            foreach (string alternate in new [] { Path.Combine(p.game,"save00"), Path.Combine(p.game,"save_shared") })
                if (Directory.Exists(alternate) && !Within(alternate,p.profile)) throw new IOException("A second portable Noita profile exists in the game folder. The effective launch profile is ambiguous; no backup was started.");
            LaunchOverrides.AssertUnambiguous(p);
            string installed = Path.Combine(root,"current","installed.json");
            var release = Json.Deserialize<Dictionary<string,object>>(Text(installed));
            object version, build, proxy;
            if (!release.TryGetValue("version",out version) || !release.TryGetValue("build",out build) || !release.TryGetValue("officialProxyVersion",out proxy)) throw new IOException("Installed release identity is incomplete.");
            p.release = "Co-op+ " + version + " build " + build + "; official proxy " + proxy;
            Add(p,"noita-profile",p.profile,true);
            if (!Directory.Exists(Path.Combine(p.profile,"save00")) || !Directory.Exists(Path.Combine(p.profile,"save_shared"))) throw new IOException("Selected Noita profile must contain save00 and save_shared: " + p.profile);
            Add(p,"proxy-state",p.state,true);
            p.emptyProxyState=Directory.GetFileSystemEntries(p.state).Length==0;
            if(p.emptyProxyState) {
                if(!confirmedJoiningClient)throw new IOException("Selected proxy state is empty. Confirm that this PC joins another player (client). An empty host state cannot provide host recovery.");
                p.clientConfirmed=true;p.role="joining client (explicitly confirmed); proxy state empty";
            }
            Add(p,"proxy-settings/proxy.ron",p.settings,false);
            Add(p,"launcher/coopplus.json",Path.Combine(root,"coopplus.json"),false);
            Add(p,"runtime/installed.json",installed,false);
            Add(p,"runtime/CoopPlus.exe",Path.Combine(root,"CoopPlus.exe"),false);
            foreach (string log in new [] { "ew_log.txt", "ew_log_old.txt" })
                Optional(p,"diagnostics/"+log,Path.Combine(root,"current","proxy",log));
            Optional(p,"diagnostics/logger.txt",Path.Combine(p.game,"logger.txt"));
            foreach (string runtime in new [] { Path.Combine(p.game,"noita.exe"),Path.Combine(root,"current","proxy","noita_proxy.exe") })
                if (!File.Exists(runtime)) throw new IOException("Required runtime is missing: " + runtime);
            // Record exact executable identities without distributing the game executable.
            Add(p,"runtime-fingerprints/noita.exe.sha256-source",Path.Combine(p.game,"noita.exe"),false);
            Add(p,"runtime-fingerprints/noita_proxy.exe.sha256-source",Path.Combine(root,"current","proxy","noita_proxy.exe"),false);
            return p;
        }
        static void Add(Plan p,string name,string path,bool dir) {
            path=Canon(path); NoLinks(path);
            if (dir ? !Directory.Exists(path) : !File.Exists(path)) throw new IOException("Required backup source is missing: " + path);
            p.sources.Add(new Source { name=name,path=path,directory=dir });
        }
        static void Optional(Plan p,string name,string path) { if (File.Exists(path)) Add(p,name,path,false); }
        public static void CheckNotRunning() {
            foreach (var process in Process.GetProcesses()) using(process) {
                string name;
                try { name=process.ProcessName.ToLowerInvariant(); } catch (InvalidOperationException) { continue; }
                if (name=="noita" || name=="noita_dev" || name=="noita_proxy" || name=="coopplus" || name=="coopupdater")
                    throw new IOException("Save & Quit Noita, then close every proxy and Co-op+ launcher before backing up. Still running: " + name + ". Nothing was stopped.");
            }
        }
        static void Tick(string point) { if (Fault!=null) Fault(point); }
        private static readonly byte[] EndOfHash = new byte[0];
        internal static string HashFile(string file, BackupWork work) {
            using (var input = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read))
            using (var sha = SHA256.Create()) {
                byte[] block = work.Buffer;
                int count;
                while ((count = input.Read(block, 0, block.Length)) > 0) {
                    work.Check();
                    sha.TransformBlock(block, 0, count, null, 0);
                    work.AddBytes(count);
                }
                sha.TransformFinalBlock(EndOfHash, 0, 0);
                return BitConverter.ToString(sha.Hash).Replace("-", "").ToLowerInvariant();
            }
        }
        static Entry Describe(string logical, FileInfo file) {
            return new Entry { path = logical, size = file.Length, modifiedUtc = file.LastWriteTimeUtc.Ticks };
        }
        static void Walk(string physical, string logical, List<Entry> result, BackupWork work) {
            work.Check();
            NoLinks(physical);
            result.Add(new Entry { path = logical, directory = true });
            foreach (var child in new DirectoryInfo(physical).EnumerateFileSystemInfos()) {
                work.Check();
                RejectLink(child.FullName, child.Attributes);
                string name = logical + "/" + child.Name;
                var file = child as FileInfo;
                if (file == null) Walk(child.FullName, name, result, work);
                else result.Add(Describe(name, file));
            }
        }
        static List<Entry> Inventory(Plan plan, string copyRoot, BackupWork work, string phase) {
            work.CheckNow();
            var entries = new List<Entry>();
            foreach (var source in plan.sources) {
                string path = copyRoot == null ? source.path : CopiedPath(copyRoot, source.name);
                if (source.directory) Walk(path, source.name, entries, work);
                else {
                    NoLinks(path);
                    entries.Add(Describe(source.name, new FileInfo(path)));
                }
            }
            foreach (var source in plan.absentSources) {
                work.Check();
                string path = copyRoot == null ? source.path : CopiedPath(copyRoot, source.name);
                NoLinks(path);
                if (File.Exists(path) || Directory.Exists(path))
                    throw new IOException("Recorded source absence changed during backup: " + source.name);
                entries.Add(new Entry { path = source.name, directory = source.directory, absent = true });
            }
            if (entries.Select(e=>e.path).Distinct(StringComparer.OrdinalIgnoreCase).Count()!=entries.Count)
                throw new IOException("Backup source paths collide.");
            var ordered = entries.OrderBy(e=>e.path,StringComparer.OrdinalIgnoreCase).ToList();
            work.Begin(phase, ordered);
            foreach (var entry in ordered) {
                work.Check();
                if (entry.directory || entry.absent) continue;
                string path = copyRoot == null ? Physical(plan,entry) : CopiedPath(copyRoot,entry.path);
                NoLinks(path);
                var before = new FileInfo(path);
                if (before.Length != entry.size || before.LastWriteTimeUtc.Ticks != entry.modifiedUtc)
                    throw new IOException("Source changed before reading: " + path);
                entry.sha256 = HashFile(path, work);
                var after = new FileInfo(path);
                if (after.Length != entry.size || after.LastWriteTimeUtc.Ticks != entry.modifiedUtc)
                    throw new IOException("Source changed while reading: " + path);
                work.FileDone();
            }
            work.End();
            return ordered;
        }
        static string CopiedPath(string root, string relative) { return Path.Combine(root,relative.Replace('/',Path.DirectorySeparatorChar)); }
        static bool Same(List<Entry> a,List<Entry> b,bool times) {
            if(a.Count!=b.Count)return false;
            for(int i=0;i<a.Count;i++)if(a[i].path!=b[i].path || a[i].directory!=b[i].directory || a[i].absent!=b[i].absent || a[i].size!=b[i].size || a[i].sha256!=b[i].sha256 || times && a[i].modifiedUtc!=b[i].modifiedUtc)return false;
            return true;
        }
        static string Physical(Plan p,Entry e) {
            var source=p.sources.Single(s=>e.path==s.name || e.path.StartsWith(s.name+"/",StringComparison.Ordinal));
            return e.path==source.name ? source.path : Path.Combine(source.path,e.path.Substring(source.name.Length+1).Replace('/',Path.DirectorySeparatorChar));
        }
        public static void ValidateDestination(Plan plan,string destination) {
            destination=Canon(destination); NoLinks(destination);
            foreach(string source in plan.sources.Concat(plan.absentSources).Select(s=>s.directory?s.path:Path.GetDirectoryName(s.path)).Concat(new[]{plan.game,plan.launcher,plan.profile}))
                if(Within(destination,Canon(source)) || Within(Canon(source),destination)) throw new IOException("Choose a backup folder outside all save, game, launcher and managed folders: " + destination);
            for(string p=destination;p!=null;p=Path.GetDirectoryName(p)) {
                if(Directory.Exists(Path.Combine(p,".git")) || File.Exists(Path.Combine(p,".git"))) throw new IOException("Backups must be outside source checkouts.");
                if(File.Exists(Path.Combine(p,"coopplus.json")) || File.Exists(Path.Combine(p,"CoopPlus.exe")) || String.Equals(Path.GetFileName(p),".coopplus-backups",StringComparison.OrdinalIgnoreCase))
                    throw new IOException("Backups must be outside every Co-op+ installation and its managed updater folders.");
            }
        }
        public static string Run(string root,string destination,CancellationToken token,Action<string> status) { return Run(root,destination,token,status,false); }
        public static string Run(string root,string destination,CancellationToken token,Action<string> status,bool confirmedJoiningClient) {
            return RunSelected(() => Discover(root,confirmedJoiningClient),destination,token,status);
        }
        // Launcher integration supplies its effective, validated paths directly. The
        // copy, hash, source-stability and atomic-completion engine is shared with 0.1.2.
        public static string RunSelected(Func<Plan> select,string destination,CancellationToken token,Action<string> status) {
            // Checking all Windows process identities for every tiny save file
            // dominates copying. Check at phase boundaries and during each scan,
            // with a short interval between process snapshots. Hashes and the
            // final source comparison still cover every file.
            var work = new BackupWork(token, BusyCheck, status);
            work.CheckNow();
            destination=Canon(destination);
            Plan plan=select(); ValidateDestination(plan,destination);
            if (status != null) status("Backup listing source files");
            var baseline=Inventory(plan,null,work,"scanning sources");
            Tick("inventoried");
            long total=baseline.Sum(e=>e.size), required=checked(total+Math.Max(64L*1024*1024,total/20));
            if(FreeBytes(destination)<required)throw new IOException("Not enough free space. Need " + (required/1024/1024+1) + " MB including a safety margin.");
            work.CheckNow(); NoLinks(destination); Directory.CreateDirectory(destination);
            string id=DateTime.Now.ToString("yyyy-MM-dd_HHmmss")+"-"+Guid.NewGuid().ToString("N");
            string stage=Path.Combine(destination,".incomplete-"+id), finished=Path.Combine(destination,"CoopPlus-"+id);
            if(Directory.Exists(stage) || File.Exists(stage) || Directory.Exists(finished) || File.Exists(finished)) throw new IOException("Unique backup name already exists. Retry to allocate another name.");
            Directory.CreateDirectory(stage); string data=Path.Combine(stage,"data"); Directory.CreateDirectory(data);
            try {
                work.Begin("copying", baseline);
                foreach (var entry in baseline) {
                    work.Check();
                    string target = CopiedPath(data, entry.path);
                    NoLinks(target);
                    if (entry.absent) continue;
                    if (entry.directory) { Directory.CreateDirectory(target); continue; }

                    Directory.CreateDirectory(Path.GetDirectoryName(target));
                    string source = Physical(plan, entry);
                    NoLinks(source);
                    using (var input = new FileStream(source, FileMode.Open, FileAccess.Read, FileShare.Read))
                    using (var output = new FileStream(target, FileMode.CreateNew, FileAccess.Write, FileShare.None)) {
                        byte[] buffer = work.Buffer;
                        int count;
                        while ((count = input.Read(buffer, 0, buffer.Length)) > 0) {
                            work.Check();
                            output.Write(buffer, 0, count);
                            work.AddBytes(count);
                            Tick("copy-chunk");
                        }
                        output.Flush(true);
                    }
                    File.SetLastWriteTimeUtc(target, new DateTime(entry.modifiedUtc, DateTimeKind.Utc));
                    work.FileDone();
                    Tick("copied-file");
                }
                work.End();
                Tick("copied");
                var copiedEntries = Inventory(plan, data, work, "verifying copy");
                if (!Same(baseline, copiedEntries, false))
                    throw new IOException("Copied inventory/hash verification failed. This is not a completed backup.");
                if (!Same(baseline, Inventory(select(), null, work, "rechecking sources"), true))
                    throw new IOException("Sources changed during backup. Close Noita/proxies and retry. This copy is incomplete.");
                work.CheckNow();
                Tick("verified");
                var manifest=new Manifest {createdUtc=DateTime.UtcNow.ToString("o"),verification="Inventory, SHA-256 and source stability verified",selection=plan,files=baseline.ToArray()};
                File.WriteAllText(Path.Combine(stage,"backup.json"),Json.Serialize(manifest),new UTF8Encoding(false));
                File.WriteAllText(Path.Combine(stage,"RESTORE.txt"),RestoreText(plan),new UTF8Encoding(false));
                work.CheckNow();
                NoLinks(destination);
                Directory.Move(stage,finished);
                if (status != null) status("Verified backup complete.");
                return finished;
            } catch(Exception e) {
                // Retain incomplete work without touching any earlier completed backup.
                try { File.WriteAllText(Path.Combine(stage,"INCOMPLETE.txt"),"NOT A VERIFIED BACKUP\r\n"+e.Message+"\r\nRetry after resolving the error. Earlier backups were not changed.",new UTF8Encoding(false)); } catch { }
                throw new IOException((e is OperationCanceledException ? "Backup cancelled." : e.Message)+"\r\nIncomplete files: "+stage+"\r\nEarlier backups were preserved.",e);
            }
        }
        static string RestoreText(Plan p) {
            return "Co-op+ paired backup — manual recovery reference\r\n\r\n"+p.release+"\r\n"+
                "Recorded role: "+p.role+"\r\n"+
                (p.neverInitialized ? "Explicit first-use evidence records genuine source absences in backup.json (absent:true). No proxy world/run state was fabricated. An absent entry has no payload file or directory; do not mistake that recorded absence for a corrupt copy. This snapshot cannot supply a host checkpoint or prove paired Continue.\r\n" : (p.emptyProxyState ? (p.clientConfirmed ? "This PC was explicitly confirmed as a joining client. Its existing empty proxy-state directory was preserved. The corresponding host backup from the same stopping point is also required; this client backup cannot supply host world/run state.\r\n" : "The existing proxy-state directory was empty. This automatic snapshot does not establish the PC's host/client role or a healthy host checkpoint. A matching stopped host backup is required; this empty state cannot supply host world/run recovery.\r\n") : "Nonempty proxy state alone does not establish a healthy host or a successful Continue.\r\n"))+
                "Verification covers file copying and source stability. It does not prove that the run will Continue.\r\n"+
                "Keep this original backup unchanged. Use a separate copy for any investigation/recovery.\r\n\r\n"+
                "Both PCs must Save & Quit and close Noita and every proxy at the same agreed stopping point. Each PC needs its own paired backup. This backup protects only this PC.\r\n"+
                "Restore only while all those programs are closed, with the same host/player identities, mode and matching runtime release on both PCs. Preserve any newer live files first.\r\n"+
                "Manually restore the COMPLETE noita-profile and proxy-state from data together, plus the selected proxy-settings/proxy.ron. Do not merge saves from different stopping points.\r\n"+
                "Original Noita profile: "+p.profile+"\r\nOriginal EW state: "+p.state+"\r\nOriginal EW settings: "+p.settings+"\r\n"+
                "Launcher configuration is under data/launcher; runtime identity is in data/runtime/installed.json and backup.json. The game executable fingerprint source is evidence, not an installer.\r\n"+
                "There is no restore/delete button. Have a knowledgeable reviewer establish isolated paths before trying a copied Continue. Never let an autosave/relaunch point at ordinary live saves.\r\n"+
                "Keep saves and diagnostics private; do not upload them to public GitHub.\r\n";
        }
    }
}
