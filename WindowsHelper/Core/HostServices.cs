namespace LocalAIBaseTools;

// Host-private. Extensions only receive text and optional sentence in their
// existing input object. They never receive a target handle or an edit function.
internal abstract class SelectionSnapshot(string text, string? sentence) : ISelectionSnapshotFields
{
    public CapabilitySelectionInput Input { get; } = new(text, sentence);
    public string Text => Input.Text;
    public string? Sentence => Input.Sentence;
    public abstract bool CanApply { get; }
}
