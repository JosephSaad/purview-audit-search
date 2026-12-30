using AuditSearch.Infrastructure;
using Microsoft.AspNetCore.Mvc;

namespace AuditSearch.Pages;

/// <summary>One record: what happened as a sentence, every value in words, and the raw JSON. Opening it is logged, found or not.</summary>
public sealed class RecordModel(SearchService search, CatalogService catalogs) : AppPage
{
    public AuditRecordDetail? Record { get; private set; }
    /// <summary>The record could not be read because a load is writing the records: the page says so.</summary>
    public bool Busy { get; private set; }
    public string Json { get; private set; } = "";
    public Catalog Cat { get; private set; } = Catalog.Empty;
    public string Name { get; private set; } = "";
    public string Sentence { get; private set; } = "";
    /// <summary>The address of the record's environment, where its JSON names one: Location holds the internal name.</summary>
    public string? Address { get; private set; }
    /// <summary>Every plain value of the record: its label in words, its value (a coded value in words), and its path as Purview writes it.</summary>
    public List<(string Label, string Value, string Path)> Values { get; private set; } = [];

    public async Task<IActionResult> OnGetAsync(string? id)
    {
        id = id?.Trim() ?? "";
        AuditRecordDetail? record;
        try { record = id.Length == 0 ? null : await search.GetAsync(id); }
        catch (SearchBusyException)
        {
            Busy = true;
            await Log.WriteAsync(Viewer, AccessLog.View, "/Record", $"not shown, a load was writing: {id}", 0);
            Response.StatusCode = StatusCodes.Status503ServiceUnavailable;
            return Page();
        }
        await Log.WriteAsync(Viewer, AccessLog.View, "/Record", record is null ? $"not found: {id}" : id, record is null ? 0 : 1);
        Record = record;
        if (record is null) { Response.StatusCode = StatusCodes.Status404NotFound; return Page(); }
        Cat = await catalogs.GetAsync();
        Json = SearchService.Pretty(record.AuditData);
        Name = Cat.NameOf(record.SourceKey, record.Operation);
        Sentence = Cat.Sentence(new AuditRow
        {
            SourceKey = record.SourceKey, Operation = record.Operation, UserId = record.UserId, ItemName = record.ItemName,
            Location = record.Location, ObjectId = record.ObjectId, AuditData = record.AuditData,
        }, placeByAddress: true);
        Address = Plain.EnvironmentAddress(record.AuditData);
        Values = Plain.Flatten(record.AuditData)
            .Select(v => (Cat.LabelOf(record.SourceKey, v.Path), Cat.ValueOf(record.SourceKey, v.Path, v.Value), v.Path))
            .ToList();
        return Page();
    }
}
