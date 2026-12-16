module kodap;

import std::io::path;
import std::collections::list;

fn void class_utf8(Bytes* bytes, String value)
{
    bytes.put(1, 1);
    bytes.put((ulong)value.len, 2);
    bytes.push_all((char[])value);
}

fn char[] class_fixture()
{
    Bytes bytes;
    bytes.tinit();
    bytes.put(0xcafebabe, 4); bytes.put(0, 2); bytes.put(61, 2); bytes.put(9, 2);
    class_utf8(&bytes, "sample/GreetingFacade"); // 1
    bytes.put(7, 1); bytes.put(1, 2); // 2 = Class(name=1)
    class_utf8(&bytes, "SourceFile"); // 3
    class_utf8(&bytes, "Support.kt"); // 4
    class_utf8(&bytes, "Code"); // 5
    class_utf8(&bytes, "LineNumberTable"); // 6
    class_utf8(&bytes, "greet"); // 7
    class_utf8(&bytes, "()V"); // 8
    bytes.put(0x21, 2); bytes.put(2, 2); bytes.put(0, 2); // flags, this, super
    bytes.put(0, 2); bytes.put(0, 2); bytes.put(1, 2); // interfaces, fields, methods
    bytes.put(9, 2); bytes.put(7, 2); bytes.put(8, 2); bytes.put(1, 2); // method
    bytes.put(5, 2); bytes.put(25, 4); // Code attribute header
    bytes.put(1, 2); bytes.put(0, 2); bytes.put(1, 4); bytes.put(0xb1, 1);
    bytes.put(0, 2); bytes.put(1, 2); // exceptions, nested attributes
    bytes.put(6, 2); bytes.put(6, 4); // LineNumberTable
    bytes.put(1, 2); bytes.put(0, 2); bytes.put(5, 2);
    bytes.put(1, 2); bytes.put(3, 2); bytes.put(2, 4); bytes.put(4, 2); // SourceFile
    return bytes.array_view();
}

fn void class_metadata_source_mapping() @test
{
    CompiledClass info = read_class_info(class_fixture())!!;
    assert(info.name == "sample/GreetingFacade");
    assert(info.source == "Support.kt");
    assert(info.lines.len() == 1 && info.lines[0] == 5);
    List{CompiledClass} index;
    index.tinit();
    index.push(info);
    String source = string::tformat("%s/examples/kotlin/src/Support.kt", (String)path::tcwd()!!);
    assert(class_for_line(&index, source, 5)!! == "sample.GreetingFacade");
    assert(class_for_line(&index, source, 6)!! == "");
    info.name = "other/GreetingFacade";
    index.clear(); index.push(info);
    assert(class_for_line(&index, source, 5)!! == "");
}

fn void class_metadata_rejects_truncation() @test
{
    char[] bytes = class_fixture();
    for (sz length = 0; length < bytes.len; length++)
    {
        bool failed;
        if (catch read_class_info(bytes[:length])) failed = true;
        assert(failed, "Truncated classfile unexpectedly parsed");
    }
}

fn void kotlin_package_directive() @test
{
    assert(source_package("/* package wrong */\n@file:JvmName(\"Facade\")\npackage sample.demo; // hi") == "sample/demo");
    assert(source_package("/* outer /* nested */ comment */\npackage `sample`.demo") == "sample/demo");
    assert(source_package("// package wrong\nfun main() {}") == "");
}
