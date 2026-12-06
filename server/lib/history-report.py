"""Read the rows of a Designer 8.3 repository report (native MXL format)."""

from datetime import datetime
import json
import mmap
import re
import sys


# A repository comment is a single spreadsheet cell. Reading cells keeps blank
# lines, double quotes and text resembling another version's heading intact.
TOKEN = re.compile(rb'\s*("(?:[^"]|"")*"|[{},]|[^\s{},"]+)')


def document_items(data):
    start = data.find(b"\xef\xbb\xbf{", 0, 32)
    if data[:6] != b"MOXCEL" or start < 0 or not data[-4:].rstrip().endswith(b"}"):
        raise ValueError("unexpected report")
    pos = start + 4

    def token():
        nonlocal pos
        match = TOKEN.match(data, pos)
        if not match:
            raise ValueError("truncated document")
        pos = match.end()
        return match[1]

    def item(value):
        if value == b"{":
            return list(sequence())
        if value in (b",", b"}"):
            raise ValueError("invalid field")
        return value

    def sequence():
        value = token()
        if value == b"}":
            return
        while True:
            yield item(value)
            separator = token()
            if separator == b"}":
                return
            if separator != b",":
                raise ValueError("missing separator")
            value = token()

    yield from sequence()


def cell_text(cell):
    if cell[0] == b"0" or cell[2] == [b"1", b"0"]:
        return ""
    language, count, value = cell[2]
    if language != b"1" or count != b"1" or value[0] != b'"#"' or not value[1].startswith(b'"'):
        raise ValueError("unexpected text cell")
    return value[1][1:-1].replace(b'""', b'"').decode("utf-8").replace("\r\n", "\n")


def report_rows(data):
    items = iter(document_items(data))
    if next(items) != b"8":
        raise ValueError("unsupported spreadsheet format")
    # Header through the sheet attributes, followed by the serialized row count.
    for _ in range(14):
        next(items)
    row_count = int(next(items))
    for _ in range(row_count):
        int(next(items))  # physical row index
        if next(items) != b"0":
            raise ValueError("unexpected row format")
        columns = {}
        for _ in range(int(next(items))):
            column, cell = int(next(items)), next(items)
            if column in (0, 1):
                columns[column] = cell_text(cell)
        yield columns.get(0, ""), columns.get(1, "")


def version_record(fields):
    number = fields["version"].replace("\xa0", "").replace("\u202f", "").replace(" ", "")
    if not number.isascii() or not number.isdecimal() or not fields["author"]:
        raise ValueError("invalid version metadata")
    timestamp = datetime.strptime(fields["date"] + " " + fields["time"], "%d.%m.%Y %H:%M:%S")
    return dict(version=int(number), author=fields["author"], timestamp=timestamp.isoformat(),
                comment=fields.get("comment", ""))


LABELS = {
    "Версия:": "version", "Пользователь:": "author", "Дата создания:": "date",
    "Время создания:": "time", "Комментарий:": "comment",
    "Version:": "version", "User:": "author", "Creation date:": "date",
    "Creation time:": "time", "Comment:": "comment",
}


def read_versions(data):
    record = {}
    for label, value in report_rows(data):
        field = LABELS.get(label)
        if field == "version":
            if record:
                yield version_record(record)
            record = {}
        elif not record or field is None:
            continue
        if field in record:
            raise ValueError("duplicate field")
        record[field] = value
    if not record:
        raise ValueError("no version records")
    yield version_record(record)


if __name__ == "__main__":
    try:
        with open(sys.argv[1], "rb") as report, mmap.mmap(report.fileno(), 0, access=mmap.ACCESS_READ) as data:
            json.dump(list(read_versions(data)), sys.stdout, ensure_ascii=False)
    except (OSError, UnicodeError, ValueError, TypeError, KeyError, IndexError, RuntimeError, StopIteration):
        sys.exit(1)
