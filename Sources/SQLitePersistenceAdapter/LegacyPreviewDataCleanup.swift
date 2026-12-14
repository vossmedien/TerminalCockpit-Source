enum LegacyPreviewDataCleanup {
    static func run(_ connection: SQLiteConnection) throws {
        try clearWindowReferences(connection)
        try removeSessions(connection)
        try removeProjects(connection)
    }

    private static func clearWindowReferences(_ connection: SQLiteConnection) throws {
        try connection.execute(
            """
            UPDATE window_layouts SET focused_session_id = NULL
            WHERE focused_session_id IN (
                '30000000-0000-0000-0000-000000000001',
                '30000000-0000-0000-0000-000000000002',
                '30000000-0000-0000-0000-000000000003'
            )
            """,
        )
        try connection.execute(
            """
            UPDATE window_layouts SET selected_project_id = NULL
            WHERE selected_project_id IN (
                '10000000-0000-0000-0000-000000000001',
                '10000000-0000-0000-0000-000000000002',
                '10000000-0000-0000-0000-000000000003'
            )
            """,
        )
    }

    private static func removeSessions(_ connection: SQLiteConnection) throws {
        try connection.execute(
            """
            DELETE FROM session_references
            WHERE id IN (
                '30000000-0000-0000-0000-000000000001',
                '30000000-0000-0000-0000-000000000002',
                '30000000-0000-0000-0000-000000000003'
            )
            AND thread_id = 'preview-' || id
            """,
        )
    }

    private static func removeProjects(_ connection: SQLiteConnection) throws {
        try connection.execute(
            """
            DELETE FROM projects
            WHERE (
                (id = '10000000-0000-0000-0000-000000000001' AND name = 'VSMBooking'
                    AND canonical_path = '~/Projects/VSMBooking')
                OR (id = '10000000-0000-0000-0000-000000000002' AND name = 'Milonko'
                    AND canonical_path = '~/Projects/Milonko')
                OR (id = '10000000-0000-0000-0000-000000000003' AND name = 'DisplayPilot'
                    AND canonical_path = '~/Projects/DisplayPilot')
            )
            AND NOT EXISTS (
                SELECT 1 FROM session_references WHERE session_references.project_id = projects.id
            )
            """,
        )
    }
}
