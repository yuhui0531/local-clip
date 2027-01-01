// 历史模型v6保存独立手动位置；v5在单一事务内升级，未知版本拒绝打开，by AI.Coding。
import Foundation
enum Schema {
    static let version: Int64 = 6
    /// 到期统计和删除按收藏状态及保留期限范围查找，表达式与实际过滤条件共用。
    static let retentionIndexSQL = "CREATE INDEX IF NOT EXISTS retention_expiry ON clips(isFavorite,\(captureTimeSQL))"
    /// 初次建库完整执行；未知版本拒绝而非盲目覆盖。
    static func create(_ db: SQLiteConnection, settings: SettingsSnapshot) throws {
        try db.exec("""
        CREATE TABLE clips(
          id TEXT PRIMARY KEY, contentHash TEXT NOT NULL UNIQUE,
          firstCopiedAtMs INTEGER NOT NULL,lastCopiedAtMs INTEGER NOT NULL,
          copyCount INTEGER NOT NULL CHECK(copyCount>=1),kind TEXT NOT NULL,
          isFavorite INTEGER NOT NULL CHECK(isFavorite IN(0,1)),
          sourceBundleID TEXT,sourceName TEXT NOT NULL,sourceBasis TEXT NOT NULL,
          previewText TEXT NOT NULL,title TEXT,normalizedTitle TEXT,manualPosition INTEGER NOT NULL DEFAULT 0,
          lastCapturedAtMs INTEGER,legacyRetentionAtMs INTEGER);
        CREATE TABLE items(clipID TEXT NOT NULL REFERENCES clips(id) ON DELETE CASCADE,
          itemIndex INTEGER NOT NULL CHECK(itemIndex>=0), declaredTypes TEXT NOT NULL,
          PRIMARY KEY(clipID,itemIndex));
        CREATE TABLE blobs(digest TEXT PRIMARY KEY,byteCount INTEGER NOT NULL CHECK(byteCount>=0),
          payload BLOB NOT NULL,CHECK(length(payload)=byteCount));
        CREATE TABLE representations(clipID TEXT NOT NULL,itemIndex INTEGER NOT NULL,
          type TEXT NOT NULL,blobDigest TEXT NOT NULL REFERENCES blobs(digest),
          PRIMARY KEY(clipID,itemIndex,type),
          FOREIGN KEY(clipID,itemIndex) REFERENCES items(clipID,itemIndex) ON DELETE CASCADE);
        CREATE TABLE text_content(clipID TEXT NOT NULL,itemIndex INTEGER NOT NULL,
          plainText TEXT NOT NULL,normalizedText TEXT NOT NULL,
          PRIMARY KEY(clipID,itemIndex),FOREIGN KEY(clipID,itemIndex) REFERENCES items(clipID,itemIndex) ON DELETE CASCADE);
        CREATE TABLE thumbnails(clipID TEXT PRIMARY KEY REFERENCES clips(id) ON DELETE CASCADE,
          revision INTEGER NOT NULL,encodedImage BLOB NOT NULL,byteCount INTEGER NOT NULL,CHECK(length(encodedImage)=byteCount));
        CREATE TABLE settings(singletonID INTEGER PRIMARY KEY CHECK(singletonID=1),
          schemaVersion INTEGER NOT NULL,document TEXT NOT NULL);
        CREATE TABLE store_meta(singletonID INTEGER PRIMARY KEY CHECK(singletonID=1),
          schemaVersion INTEGER NOT NULL,storeRevision INTEGER NOT NULL,lastOperationID TEXT NOT NULL);
        INSERT INTO store_meta VALUES(1,\(version),0,'');
        CREATE INDEX recent ON clips(lastCopiedAtMs DESC,id);
        CREATE INDEX manual_order ON clips(manualPosition,id);
        CREATE INDEX favorites ON clips(isFavorite,lastCopiedAtMs,firstCopiedAtMs,id);
        CREATE INDEX blob_references ON representations(blobDigest);
        PRAGMA user_version=\(version);
        """)
        try db.exec(retentionIndexSQL)
        try createCategories(db)
        try db.exec(imageTextSQL)
        try db.exec(fileCopiesSQL)
        try writeSettings(db, settings)
    }
    /// 旧库升级保留复制身份和原顺序；结构、版本与配置标记一并提交或回滚。
    static func migrateV5(_ db: SQLiteConnection) throws {
        guard try db.scalarInt("SELECT schemaVersion FROM settings WHERE singletonID=1") == 5 else { throw StoreError.incompatibleSchema }
        _ = try storeRevision(db, expectedVersion: 5)
        try db.exec("""
        ALTER TABLE clips ADD COLUMN manualPosition INTEGER NOT NULL DEFAULT 0;
        WITH ordered AS (SELECT id,ROW_NUMBER() OVER (ORDER BY lastCopiedAtMs DESC,id) AS position FROM clips)
        UPDATE clips SET manualPosition=(SELECT position FROM ordered WHERE ordered.id=clips.id);
        CREATE INDEX manual_order ON clips(manualPosition,id);
        UPDATE settings SET schemaVersion=6;
        UPDATE store_meta SET schemaVersion=6;
        PRAGMA user_version=6;
        """)
    }
    /// 图片文字索引是可重建的派生数据：按记录与图片项保存，blobDigest绑定识别所用的原图表示，表示被替换后旧结果自动失效。
    /// v5已有的派生扩展继续按需补建；normalizedText为空表示无文字或无法识别，不再重试，by AI.Coding。
    static let imageTextSQL = """
    CREATE TABLE IF NOT EXISTS image_text(clipID TEXT NOT NULL,itemIndex INTEGER NOT NULL,blobDigest TEXT NOT NULL,normalizedText TEXT NOT NULL,
      PRIMARY KEY(clipID,itemIndex),FOREIGN KEY(clipID,itemIndex) REFERENCES items(clipID,itemIndex) ON DELETE CASCADE);
    """
    /// v6 按需建立首项长文索引。使用持久 SQL 触发器，旧版写入同样会清除过期结果。
    /// REPLACE 不一定触发删除回调，因此插入时也要失效。新索引在正文写入后生成。
    static let longTextIndexSQL = """
    CREATE TABLE IF NOT EXISTS long_text_index(clipID TEXT PRIMARY KEY,sketch BLOB NOT NULL,
      FOREIGN KEY(clipID) REFERENCES clips(id) ON DELETE CASCADE);
    CREATE TRIGGER IF NOT EXISTS long_text_index_insert AFTER INSERT ON text_content
      WHEN NEW.itemIndex=0 BEGIN
        DELETE FROM long_text_index WHERE clipID=NEW.clipID;
      END;
    CREATE TRIGGER IF NOT EXISTS long_text_index_delete AFTER DELETE ON text_content
      WHEN OLD.itemIndex=0 BEGIN
        DELETE FROM long_text_index WHERE clipID=OLD.clipID;
      END;
    CREATE TRIGGER IF NOT EXISTS long_text_index_update AFTER UPDATE ON text_content
      WHEN OLD.itemIndex=0 OR NEW.itemIndex=0 BEGIN
        DELETE FROM long_text_index WHERE clipID IN (OLD.clipID,NEW.clipID);
      END;
    """
    /// 仅新采集的纯文本加 HTML 可跳过旧解析器校正。任一输入变化均撤销证明。
    /// 原始字节正常情况下只插入不更新，替换同摘要的 BLOB 也必须失效。
    static let longTextHTMLGuards = """
    CREATE TRIGGER IF NOT EXISTS long_text_html_preview AFTER UPDATE OF previewText,contentHash ON clips BEGIN
      DELETE FROM long_text_index WHERE clipID=OLD.id;
    END;
    CREATE TRIGGER IF NOT EXISTS long_text_html_add AFTER INSERT ON representations BEGIN
      DELETE FROM long_text_index WHERE clipID=NEW.clipID;
    END;
    CREATE TRIGGER IF NOT EXISTS long_text_html_remove AFTER DELETE ON representations BEGIN
      DELETE FROM long_text_index WHERE clipID=OLD.clipID;
    END;
    CREATE TRIGGER IF NOT EXISTS long_text_html_change AFTER UPDATE ON representations BEGIN
      DELETE FROM long_text_index WHERE clipID IN (OLD.clipID,NEW.clipID);
    END;
    CREATE TRIGGER IF NOT EXISTS long_text_html_blob AFTER UPDATE ON blobs BEGIN
      DELETE FROM long_text_index WHERE clipID IN (SELECT clipID FROM representations WHERE blobDigest=OLD.digest);
    END;
    CREATE TRIGGER IF NOT EXISTS long_text_html_replace AFTER INSERT ON blobs BEGIN
      DELETE FROM long_text_index WHERE clipID IN (SELECT clipID FROM representations WHERE blobDigest=NEW.digest);
    END;
    """
    /// 附加表兼容已有 v6 历史，副本随项目删除，不改变原剪贴板表示和指纹。
    static let fileCopiesSQL = """
    CREATE TABLE IF NOT EXISTS file_copies(clipID TEXT NOT NULL,itemIndex INTEGER NOT NULL,
      digest TEXT NOT NULL,byteCount INTEGER NOT NULL CHECK(byteCount>=0),
      payload BLOB NOT NULL CHECK(length(payload)=byteCount),
      PRIMARY KEY(clipID,itemIndex),FOREIGN KEY(clipID,itemIndex) REFERENCES items(clipID,itemIndex) ON DELETE CASCADE);
    """
    /// 分类与归属同库保存，删除历史会级联移除归属，原始表示不重复存储。
    private static func createCategories(_ db: SQLiteConnection) throws {
        try db.exec("""
        CREATE TABLE categories(id TEXT PRIMARY KEY,name TEXT NOT NULL,
          normalizedName TEXT NOT NULL UNIQUE,createdAtMs INTEGER NOT NULL,colorHex TEXT NOT NULL,position INTEGER NOT NULL);
        CREATE TABLE clip_categories(categoryID TEXT NOT NULL REFERENCES categories(id) ON DELETE CASCADE,
          clipID TEXT NOT NULL REFERENCES clips(id) ON DELETE CASCADE,position INTEGER NOT NULL,PRIMARY KEY(categoryID,clipID));
        CREATE INDEX clip_category_memberships ON clip_categories(clipID,categoryID);
        """)
    }
    /// 配置是单例事实；JSON 仅编码结构化字段，不存第二份设置副本。
    static func writeSettings(_ db: SQLiteConnection, _ settings: SettingsSnapshot) throws {
        let document = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
        try db.run("INSERT OR REPLACE INTO settings VALUES(1,?,?)", [.integer(version), .text(document)])
    }
    /// 直接读取时校验单例版本，并按写入规则校验文档。
    static func readSettings(_ db: SQLiteConnection, expectedVersion: Int64 = version, allowSmallQuota: Bool = false) throws -> SettingsSnapshot {
        try decodeSettings(db.readSettingsDocument(expectedVersion: expectedVersion), allowSmallQuota: allowSmallQuota)
    }

    /// 只接受完整的 UTF-8 JSON，异常值不能参与采集、自动到期或容量淘汰。
    static func decodeSettings(_ document: Data, allowSmallQuota: Bool) throws -> SettingsSnapshot {
        // JSON 里的 NUL 必须转义。拒绝字面 NUL 可避免把非 UTF-8 文档交给解码器自动识别其他编码。
        guard !document.contains(0), String(data: document, encoding: .utf8) != nil,
              let settings = try? JSONDecoder().decode(SettingsSnapshot.self, from: document) else {
            throw StoreError.invalidSettings
        }
        try settings.validate(allowSmallQuota: allowSmallQuota)
        return settings
    }

    /// 版本是确认令牌的安全边界。缺行或字段类型错误不能折算为初始版本。
    static func storeRevision(_ db: SQLiteConnection, expectedVersion: Int64 = version) throws -> Int64 {
        let rows = try db.rows("SELECT singletonID,schemaVersion,storeRevision,lastOperationID FROM store_meta LIMIT 2")
        guard rows.count == 1, let row = rows.first,
              case .integer(1) = row["singletonID"],
              case .integer(let schemaVersion) = row["schemaVersion"], schemaVersion == expectedVersion,
              case .integer(let revision) = row["storeRevision"], revision >= 0,
              case .text = row["lastOperationID"] else { throw StoreError.corruptPayload }
        return revision
    }
}
