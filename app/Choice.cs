namespace Stamp;

/// <summary>A small window with one sentence and one or two buttons. Every word is given by the caller, from data or from the server.</summary>
internal sealed class Choice : Form
{
    private int chosen = -1;

    private Choice(string title, string sentence, string[] buttons, Icon? icon)
    {
        Text = title; Name = "choice";
        if (icon != null) { Icon = icon; }
        FormBorderStyle = FormBorderStyle.FixedDialog; MaximizeBox = false; MinimizeBox = false; ShowInTaskbar = false;
        StartPosition = FormStartPosition.CenterParent; AutoScaleMode = AutoScaleMode.Dpi;
        AutoSize = true; AutoSizeMode = AutoSizeMode.GrowAndShrink; Padding = new Padding(16);
        var rows = new TableLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, ColumnCount = 1, Dock = DockStyle.Fill };
        rows.Controls.Add(new Label { Text = sentence, AutoSize = true, MaximumSize = new Size(LogicalToDeviceUnits(460), 0), Margin = new Padding(0, 0, 0, 16) });
        var row = new FlowLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, FlowDirection = FlowDirection.LeftToRight };
        for (var i = 0; i < buttons.Length; i++)
        {
            var index = i;
            var b = new Button { Text = buttons[i], Name = "choice" + i, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Padding = new Padding(8, 4, 8, 4) };
            b.Click += (_, _) => { chosen = index; Close(); };
            row.Controls.Add(b);
            if (i == 0) { AcceptButton = b; }
        }
        rows.Controls.Add(row);
        Controls.Add(rows);
    }

    /// <summary>The number of the button, or -1 when the window was closed without one.</summary>
    public static int Ask(IWin32Window owner, string title, string sentence, string[] buttons, Icon? icon)
    {
        using var c = new Choice(title, sentence, buttons, icon);
        c.ShowDialog(owner);
        return c.chosen;
    }
}
