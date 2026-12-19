import MacMCPCore

/// All tools. Order matches the tools/list response order.
public enum AllTools {
  public static func make() -> [ToolSpec] {
    var tools: [ToolSpec] = []
    tools += AccessTools.all
    tools += RemindersTools.all
    tools += CalendarTools.all
    tools += ContactsTools.all
    tools += NotesTools.all
    tools += MailTools.all
    tools += MessagesTools.all
    tools += PhotosTools.all
    tools += NotifyTools.all
    tools += [FilesTools.read, FilesTools.write, FilesTools.delete]
    return tools
  }
}
