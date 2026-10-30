use super::Converter;
use crate::catalog::Entry;
use crate::kind::extension;
use crate::textdoc::TextPdf;
use crate::{Progress, Result, bail, helpers, output};
use std::path::{Path, PathBuf};

pub type Rows = Vec<Vec<String>>;

pub struct TableConverter;

impl Converter for TableConverter {
    fn availability(&self, file: &Path, _format: &Entry) -> std::result::Result<Option<String>, String> {
        // Numbers files are a macOS format; calamine reads XLSX, XLS and ODS.
        if extension(file) == "numbers" {
            return Err("Numbers files can only be opened on a Mac.".into());
        }
        Ok(None)
    }

    fn convert(&self, file: &Path, format: &Entry, progress: Progress) -> Result<Vec<PathBuf>> {
        let rows = read(file)?;
        let out = output::path_for(file, &format.ext, "");
        match format.id.as_str() {
            "csv" => std::fs::write(&out, delimited(&rows, ','))?,
            "tsv" => std::fs::write(&out, delimited(&rows, '\t'))?,
            "md" => std::fs::write(&out, markdown(&rows))?,
            "html" => std::fs::write(&out, html(&rows))?,
            "json" => std::fs::write(&out, json(&rows)?)?,
            "xlsx" => write_xlsx(&rows, &out)?,
            "pdf" => pdf(&rows, &out)?,
            other => bail!("Unknown spreadsheet target {other}"),
        }
        progress(1.0);
        Ok(vec![out])
    }
}

pub fn read(file: &Path) -> Result<Rows> {
    match extension(file).as_str() {
        "csv" => Ok(parse_delimited(&std::fs::read_to_string(file)?, b',')),
        "tsv" => Ok(parse_delimited(&std::fs::read_to_string(file)?, b'\t')),
        "xlsx" | "xls" | "ods" => {
            use calamine::{Data, Reader, open_workbook_auto};
            let mut wb = open_workbook_auto(file)?;
            let Some(Ok(range)) = wb.worksheet_range_at(0) else { bail!("The workbook has no sheet") };
            Ok(range
                .rows()
                .map(|r| {
                    r.iter()
                        .map(|c| match c {
                            Data::Empty => String::new(),
                            Data::Float(f) if f.fract() == 0.0 && f.abs() < 1e15 => format!("{}", *f as i64),
                            other => other.to_string(),
                        })
                        .collect()
                })
                .collect())
        }
        other => bail!("Cannot read {} tables", other.to_uppercase()),
    }
}

/// RFC 4180: quotes, doubled quotes and newlines inside quoted fields.
pub fn parse_delimited(text: &str, sep: u8) -> Rows {
    csv::ReaderBuilder::new()
        .delimiter(sep)
        .has_headers(false)
        .flexible(true)
        .from_reader(text.as_bytes())
        .records()
        .filter_map(|r| r.ok())
        .map(|r| r.iter().map(String::from).collect())
        .collect()
}

pub fn delimited(rows: &Rows, sep: char) -> String {
    rows.iter()
        .map(|r| {
            r.iter()
                .map(|f| if f.contains(sep) || f.contains('"') || f.contains('\n') { format!("\"{}\"", f.replace('"', "\"\"")) } else { f.clone() })
                .collect::<Vec<_>>()
                .join(&sep.to_string())
        })
        .collect::<Vec<_>>()
        .join("\n")
        + "\n"
}

pub fn markdown(rows: &Rows) -> String {
    let Some(head) = rows.first() else { return String::new() };
    let w = rows.iter().map(Vec::len).max().unwrap_or(0);
    let line = |r: &Vec<String>| {
        "| ".to_string() + &(0..w).map(|i| r.get(i).map(|s| s.replace('|', "\\|")).unwrap_or_default()).collect::<Vec<_>>().join(" | ") + " |"
    };
    let mut s = line(head) + "\n|" + &" --- |".repeat(w) + "\n";
    for r in rows.iter().skip(1) {
        s += &(line(r) + "\n");
    }
    s
}

pub fn html(rows: &Rows) -> String {
    let esc = |s: &str| s.replace('&', "&amp;").replace('<', "&lt;");
    let mut s = String::from(
        "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><style>table{border-collapse:collapse;font-family:system-ui}td,th{border:1px solid #ccc;padding:4px 8px}</style></head><body><table>\n",
    );
    for (i, r) in rows.iter().enumerate() {
        let tag = if i == 0 { "th" } else { "td" };
        s += &format!("<tr>{}</tr>\n", r.iter().map(|c| format!("<{tag}>{}</{tag}>", esc(c))).collect::<String>());
    }
    s + "</table></body></html>\n"
}

pub fn json(rows: &Rows) -> Result<String> {
    let Some(head) = rows.first() else { return Ok("[]".into()) };
    let objs: Vec<serde_json::Map<String, serde_json::Value>> = rows
        .iter()
        .skip(1)
        .map(|r| {
            head.iter()
                .enumerate()
                .map(|(i, k)| {
                    let key = if k.is_empty() { format!("column{}", i + 1) } else { k.clone() };
                    (key, serde_json::Value::String(r.get(i).cloned().unwrap_or_default()))
                })
                .collect()
        })
        .collect();
    Ok(serde_json::to_string_pretty(&objs)?)
}

pub fn write_xlsx(rows: &Rows, out: &Path) -> Result<()> {
    let mut wb = rust_xlsxwriter::Workbook::new();
    let sheet = wb.add_worksheet();
    for (ri, r) in rows.iter().enumerate() {
        for (ci, v) in r.iter().enumerate() {
            // Numbers stay numbers, but "007" keeps its zeros.
            let numeric = v.parse::<f64>().ok().filter(|_| !v.starts_with('0') || v == "0" || v.starts_with("0."));
            match numeric {
                Some(n) => sheet.write_number(ri as u32, ci as u16, n)?,
                None if !v.is_empty() => sheet.write_string(ri as u32, ci as u16, v)?,
                None => sheet,
            };
        }
    }
    wb.save(out)?;
    Ok(())
}

fn pdf(rows: &Rows, out: &Path) -> Result<()> {
    if let Some(soffice) = helpers::current().soffice {
        let tmp = output::TempDir::new()?;
        let csv = tmp.path().join(format!("{}.csv", output::stem(out)));
        std::fs::write(&csv, delimited(rows, ','))?;
        helpers::run(&soffice, crate::args!["--headless", "--convert-to", "pdf", "--outdir", tmp.path(), &csv])?;
        std::fs::copy(csv.with_extension("pdf"), out)?;
        return Ok(());
    }
    // Columns padded to their widest cell, in a monospaced font.
    let w = rows.iter().map(Vec::len).max().unwrap_or(0);
    let widths: Vec<usize> = (0..w).map(|i| rows.iter().map(|r| r.get(i).map_or(0, |c| c.chars().count())).max().unwrap_or(0).min(40)).collect();
    let lines = rows
        .iter()
        .map(|r| {
            let line = (0..w).map(|i| format!("{:<width$}", r.get(i).map(String::as_str).unwrap_or(""), width = widths[i])).collect::<Vec<_>>().join("  ");
            (9.0, line.trim_end().to_string())
        })
        .collect();
    TextPdf { font: "Courier", lines }.write(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rows() -> Rows {
        parse_delimited("name,age\nAda,36\n\"Grace, Brewster\",85\n", b',')
    }

    #[test]
    fn writes_every_text_format() {
        assert_eq!(delimited(&rows(), '\t'), "name\tage\nAda\t36\nGrace, Brewster\t85\n");
        assert!(markdown(&rows()).starts_with("| name | age |\n| --- | --- |\n| Ada | 36 |"));
        assert!(html(&rows()).contains("<th>name</th>"));
        assert_eq!(serde_json::from_str::<serde_json::Value>(&json(&rows()).unwrap()).unwrap()[1]["name"], "Grace, Brewster");
    }

    #[test]
    fn xlsx_round_trips() {
        let d = tempfile::tempdir().unwrap();
        let p = d.path().join("t.xlsx");
        write_xlsx(&rows(), &p).unwrap();
        assert_eq!(read(&p).unwrap(), rows());
    }
}
