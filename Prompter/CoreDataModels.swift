import CoreData

private let placeholderUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

@objc(CDPrompt)
public class CDPrompt: NSManagedObject {
    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil || id == placeholderUUID {
            id = UUID()
        }
    }
}

extension CDPrompt {
    @nonobjc public class func fetchRequest() -> NSFetchRequest<CDPrompt> {
        NSFetchRequest<CDPrompt>(entityName: "CDPrompt")
    }

    @NSManaged public var id: UUID?
    @NSManaged public var title: String
    @NSManaged public var bodyText: String
    @NSManaged public var bodyRTFD: Data?
    @NSManaged public var bodySize: Int64
    @NSManaged public var starColorRaw: String?
    @NSManaged public var isProtected: Bool
    @NSManaged public var createdAt: Date?
    @NSManaged public var updatedAt: Date?
    @NSManaged public var group: CDGroup?
    @NSManaged public var tags: Set<CDTag>
    @NSManaged public var attachments: Set<CDAttachment>
}

@objc(CDGroup)
public class CDGroup: NSManagedObject {
    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil || id == placeholderUUID {
            id = UUID()
        }
    }
}

extension CDGroup {
    @nonobjc public class func fetchRequest() -> NSFetchRequest<CDGroup> {
        NSFetchRequest<CDGroup>(entityName: "CDGroup")
    }

    @NSManaged public var id: UUID?
    @NSManaged public var name: String
    @NSManaged public var order: Int32
    @NSManaged public var parent: CDGroup?
    @NSManaged public var children: Set<CDGroup>
    @NSManaged public var prompts: Set<CDPrompt>
}

@objc(CDAttachment)
public class CDAttachment: NSManagedObject {
    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil || id == placeholderUUID {
            id = UUID()
        }
    }
}

extension CDAttachment {
    @nonobjc public class func fetchRequest() -> NSFetchRequest<CDAttachment> {
        NSFetchRequest<CDAttachment>(entityName: "CDAttachment")
    }

    @NSManaged public var id: UUID?
    @NSManaged public var fileName: String
    @NSManaged public var data: Data?
    @NSManaged public var fileSize: Int64
    @NSManaged public var typeIdentifier: String?
    @NSManaged public var order: Int32
    @NSManaged public var createdAt: Date?
    @NSManaged public var prompt: CDPrompt?
}

@objc(CDTag)
public class CDTag: NSManagedObject {
    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil || id == placeholderUUID {
            id = UUID()
        }
    }
}

extension CDTag {
    @nonobjc public class func fetchRequest() -> NSFetchRequest<CDTag> {
        NSFetchRequest<CDTag>(entityName: "CDTag")
    }

    @NSManaged public var id: UUID?
    @NSManaged public var name: String
    @NSManaged public var order: Int32
    @NSManaged public var prompts: Set<CDPrompt>
}
