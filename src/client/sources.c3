module kodap;

import std::io, std::io::path;
import std::collections::list;

struct SourceDocument
{
    String path;
    String filename;
    String package_name;
}

fn void register_source(List{SourceDocument}* sources, String filename)
{
    String? absolute = (String)filename.to_absolute_path(tmem);
    if (catch absolute) return;
    foreach (source : *sources) if (source.path == absolute) return;
    char[]? bytes = file::load_temp(absolute);
    if (catch bytes) return; // Missing/unreadable source is not a debug-session failure.
    sources.push({ .path = absolute, .filename = absolute.tsplit("/")[^1],
        .package_name = source_package((String)bytes) });
}

fn void collect_sources(List{SourceDocument}* sources, String directory)
{
    if (path::is_file((Path)directory)) { register_source(sources, directory); return; }
    PathList? files = path::ls(tmem, (Path)directory, no_symlinks: true, relative: false);
    if (catch files) return;
    foreach (filename : files)
    {
        String path = (String)filename;
        String name = path.tsplit("/")[^1];
        if (path::is_dir(filename))
        {
            if (name.starts_with(".") || name == "out" || name == "build" || name == "target"
                || name == "node_modules") continue;
            collect_sources(sources, path);
        }
        else if (name.ends_with(".kt") || name.ends_with(".java")) { register_source(sources, path); }
    }
}

fn String local_source(List{SourceDocument}* sources, String class_name, String filename)
{
    String package_name = "";
    if (try slash = class_name.rindex_of("/")) package_name = class_name[:slash];
    String result;
    foreach (source : *sources)
    {
        if (source.filename != filename || source.package_name != package_name) continue;
        if (!path::is_file((Path)source.path)) continue;
        if (result != "" && result != source.path) return "";
        result = source.path;
    }
    return result;
}
