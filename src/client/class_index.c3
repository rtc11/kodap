module kodap;

import std::io, std::io::path;
import std::collections::list;

// Read the compiler's SourceFile and LineNumberTable attributes. This works
// with Kotlin file facades, @JvmName, objects and nested classes without
// guessing JVM class names from a source filename.
struct CompiledClass
{
    String name;
    String source;
    List{int} lines;
}

fn char[]? Cursor.take(&self, ulong size)
{
    if (size > (ulong)(self.bytes.len - self.offset)) return INVALID_PACKET~;
    char[] result = self.bytes[self.offset:(sz)size];
    self.offset += (sz)size;
    return result;
}

fn String? cp_string(String[] pool, ulong index)
{
    if (index == 0 || index >= (ulong)pool.len) return INVALID_PACKET~;
    return pool[(sz)index];
}

fn void? class_attributes(Cursor* cursor, String[] pool, CompiledClass* info, bool code = false)
{
    int count = (int)cursor.number(2)!;
    for (int i = 0; i < count; i++)
    {
        String name = cp_string(pool, cursor.number(2)!)!;
        ulong length = cursor.number(4)!;
        Cursor attr = { .bytes = cursor.take(length)! };
        if (name == "SourceFile") info.source = cp_string(pool, attr.number(2)!)!;
        if (name == "Code" && code)
        {
            attr.take(4)!; // max_stack, max_locals
            ulong bytecode = attr.number(4)!;
            attr.take(bytecode)!;
            ulong exceptions = attr.number(2)!;
            attr.take(exceptions * 8)!;
            class_attributes(&attr, pool, info)!;
        }
        if (name == "LineNumberTable")
        {
            int entries = (int)attr.number(2)!;
            for (int j = 0; j < entries; j++)
            {
                attr.number(2)!;
                info.lines.push((int)attr.number(2)!);
            }
        }
    }
}

fn CompiledClass? read_class_info(char[] bytes)
{
    Cursor cursor = { .bytes = bytes };
    if (cursor.number(4)! != 0xcafebabe) return INVALID_PACKET~;
    cursor.take(4)!; // minor/major version
    int constants = (int)cursor.number(2)!;
    String[] pool = alloc::new_array(tmem, String, constants);
    ushort[] classes = alloc::new_array(tmem, ushort, constants);
    for (int i = 1; i < constants; i++)
    {
        int tag = (int)cursor.number(1)!;
        switch (tag)
        {
            case 1:
                ulong length = cursor.number(2)!;
                pool[i] = (String)cursor.take(length)!;
            case 7: classes[i] = (ushort)cursor.number(2)!;
            case 3: case 4: case 9: case 10: case 11: case 12: case 17: case 18:
                cursor.take(4)!;
            case 5: case 6:
                cursor.take(8)!;
                i++;
                if (i >= constants) return INVALID_PACKET~;
            case 8: case 16: case 19: case 20: cursor.take(2)!;
            case 15: cursor.take(3)!;
            default: return INVALID_PACKET~;
        }
    }
    cursor.number(2)!; // access flags
    ulong this_class = cursor.number(2)!;
    if (this_class == 0 || this_class >= (ulong)classes.len) return INVALID_PACKET~;
    CompiledClass info;
    info.name = cp_string(pool, classes[(sz)this_class])!;
    info.lines.tinit();
    cursor.number(2)!; // superclass
    ulong interfaces = cursor.number(2)!;
    cursor.take(interfaces * 2)!;
    for (int group = 0; group < 2; group++) // fields, then methods
    {
        int members = (int)cursor.number(2)!;
        for (int i = 0; i < members; i++)
        {
            cursor.take(6)!; // access, name, descriptor
            class_attributes(&cursor, pool, &info, group == 1)!;
        }
    }
    class_attributes(&cursor, pool, &info)!;
    return info;
}

fn void? index_classes(List{CompiledClass}* index, String directory)
{
    PathList files = path::ls(tmem, (Path)directory, no_dirs: true, no_symlinks: true,
        mask: "*.class", recursive: true, relative: false)!;
    foreach (filename : files)
    {
        char[] bytes = file::load_temp((String)filename)!;
        index.push(read_class_info(bytes)!);
    }
}

fn String source_package(String text)
{
    // Drop comments before recognizing a package directive. A package path
    // need not match the directory containing a Kotlin source file.
    Bytes clean;
    clean.tinit();
    int nesting;
    for (sz i = 0; i < text.len; i++)
    {
        if (i + 1 < text.len && text[i:2] == "/*") { nesting++; i++; continue; }
        if (nesting)
        {
            if (i + 1 < text.len && text[i:2] == "*/") { nesting--; i++; }
            continue;
        }
        if (i + 1 < text.len && text[i:2] == "//")
        {
            while (i < text.len && text[i] != '\n') i++;
            clean.push('\n');
            continue;
        }
        clean.push(text[i]);
    }
    foreach (line : ((String)clean.array_view()).tsplit("\n"))
    {
        String directive = line.trim();
        if (!directive.starts_with("package ") && !directive.starts_with("package\t")) continue;
        String name = directive[7..].trim().tsplit(";", 2)[0].trim();
        return name.treplace("`", "").treplace(".", "/");
    }
    return "";
}

fn String? class_for_line(List{CompiledClass}* index, String source_path, int line)
{
    String filename = source_path.tsplit("/")[^1];
    String package_name = source_package((String)file::load_temp(source_path)!);
    String result;
    foreach (info : *index)
    {
        if (info.source != filename) continue;
        String parent = "";
        if (try slash = info.name.rindex_of("/")) parent = info.name[:slash];
        if (parent != package_name) continue;
        foreach (candidate : info.lines)
        {
            if (candidate != line) continue;
            if (result != "" && result != info.name) return INVALID_DAP~;
            result = info.name;
            break;
        }
    }
    return result.treplace("/", ".");
}
