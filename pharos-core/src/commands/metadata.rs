
use crate::db::postgres;
use crate::models::{AnalyzeResult, ColumnInfo, ConstraintInfo, FunctionInfo, IndexInfo, PartitionRef, SchemaColumnInfo, SchemaDraftFacts, SchemaInfo, TableInfo};
use crate::state::AppState;

/// Get all schemas for a connection
pub async fn get_schemas(
    connection_id: String,
    state: &AppState,
) -> Result<Vec<SchemaInfo>, String> {
    if state.engine_of(&connection_id) == crate::models::Engine::Duckdb {
        return super::duck::schemas(connection_id, state).await;
    }
    let pool = state.require_pool(&connection_id)?;
    // Settings ▸ Navigator ▸ Show system schemas, from the cached blob the
    // state holds — never a fresh read of SQLite per call.
    let include_system = state.settings().navigator.show_system_schemas;

    postgres::get_schemas(&pool, include_system)
        .await
        .map_err(|e| e.to_string())
}

/// Get all tables for a schema
pub async fn get_tables(
    connection_id: String,
    schema_name: String,
    state: &AppState,
) -> Result<Vec<TableInfo>, String> {
    if state.engine_of(&connection_id) == crate::models::Engine::Duckdb {
        return super::duck::tables(connection_id, schema_name, state).await;
    }
    let pool = state.require_pool(&connection_id)?;
    // Settings ▸ Navigator ▸ Group inherited tables, from the cached blob the
    // state holds — never a fresh read of SQLite per call.
    let inheritance = state.settings().navigator.inheritance_grouping;

    postgres::get_tables(&pool, &schema_name, inheritance)
        .await
        .map_err(|e| e.to_string())
}

/// Get direct child partitions of a partitioned parent.
pub async fn get_partitions(
    connection_id: String,
    schema_name: String,
    parent_table: String,
    state: &AppState,
) -> Result<Vec<TableInfo>, String> {
    // DuckDB has no partitions.
    if state.engine_of(&connection_id) == crate::models::Engine::Duckdb {
        return Ok(Vec::new());
    }
    let pool = state.require_pool(&connection_id)?;
    let inheritance = state.settings().navigator.inheritance_grouping;

    postgres::get_partitions(&pool, &schema_name, &parent_table, inheritance)
        .await
        .map_err(|e| e.to_string())
}

/// Get parent→child partition name map for a schema (filter index).
pub async fn get_partition_map(
    connection_id: String,
    schema_name: String,
    state: &AppState,
) -> Result<Vec<PartitionRef>, String> {
    // DuckDB has no partitions.
    if state.engine_of(&connection_id) == crate::models::Engine::Duckdb {
        return Ok(Vec::new());
    }
    let pool = state.require_pool(&connection_id)?;
    let inheritance = state.settings().navigator.inheritance_grouping;

    postgres::get_partition_map(&pool, &schema_name, inheritance)
        .await
        .map_err(|e| e.to_string())
}

/// Analyze unanalyzed tables in a schema to populate row count estimates.
/// Returns which tables were attempted and which had permission errors.
/// Skips tables already known to be permission-denied for this session.
pub async fn analyze_schema(
    connection_id: String,
    schema_name: String,
    state: &AppState,
) -> Result<AnalyzeResult, String> {
    if state.engine_of(&connection_id) == crate::models::Engine::Duckdb {
        return super::duck::analyze_schema(connection_id, schema_name, state).await;
    }
    state.require_writable(&connection_id)?;
    let pool = state.require_pool(&connection_id)?;

    let cached_denied = state.get_analyze_denied(&connection_id, &schema_name);
    let inheritance = state.settings().navigator.inheritance_grouping;

    let result = postgres::analyze_schema(&pool, &schema_name, &cached_denied, inheritance)
        .await
        .map_err(|e| e.to_string())?;

    // Cache any newly discovered permission-denied tables
    state.add_analyze_denied(&connection_id, &schema_name, &result.permission_denied_tables);

    Ok(result)
}

/// Get all columns for a table
pub async fn get_columns(
    connection_id: String,
    schema_name: String,
    table_name: String,
    state: &AppState,
) -> Result<Vec<ColumnInfo>, String> {
    if state.engine_of(&connection_id) == crate::models::Engine::Duckdb {
        return super::duck::columns(connection_id, schema_name, table_name, state).await;
    }
    let pool = state.require_pool(&connection_id)?;

    postgres::get_columns(&pool, &schema_name, &table_name)
        .await
        .map_err(|e| e.to_string())
}

/// Get all columns for all tables in a schema (batch)
pub async fn get_schema_columns(
    connection_id: String,
    schema_name: String,
    state: &AppState,
) -> Result<Vec<SchemaColumnInfo>, String> {
    if state.engine_of(&connection_id) == crate::models::Engine::Duckdb {
        return super::duck::schema_columns(connection_id, schema_name, state).await;
    }
    let pool = state.require_pool(&connection_id)?;

    postgres::get_schema_columns(&pool, &schema_name)
        .await
        .map_err(|e| e.to_string())
}

/// Foreign keys, enum labels, real type names and comments for one schema —
/// what "Describe a query" adds to the cached catalogue.
pub async fn get_schema_draft_facts(
    connection_id: String,
    schema_name: String,
    state: &AppState,
) -> Result<SchemaDraftFacts, String> {
    if state.engine_of(&connection_id) == crate::models::Engine::Duckdb {
        return super::duck::draft_facts(connection_id, schema_name, state).await;
    }
    let pool = state.require_pool(&connection_id)?;

    postgres::get_schema_draft_facts(&pool, &schema_name).await
}

/// Get indexes for a table
pub async fn get_table_indexes(
    connection_id: String,
    schema_name: String,
    table_name: String,
    state: &AppState,
) -> Result<Vec<IndexInfo>, String> {
    if state.engine_of(&connection_id) == crate::models::Engine::Duckdb {
        return super::duck::indexes(connection_id, schema_name, table_name, state).await;
    }
    let pool = state.require_pool(&connection_id)?;

    postgres::get_table_indexes(&pool, &schema_name, &table_name)
        .await
        .map_err(|e| e.to_string())
}

/// Get constraints for a table
pub async fn get_table_constraints(
    connection_id: String,
    schema_name: String,
    table_name: String,
    state: &AppState,
) -> Result<Vec<ConstraintInfo>, String> {
    if state.engine_of(&connection_id) == crate::models::Engine::Duckdb {
        return super::duck::constraints(connection_id, schema_name, table_name, state).await;
    }
    let pool = state.require_pool(&connection_id)?;

    postgres::get_table_constraints(&pool, &schema_name, &table_name)
        .await
        .map_err(|e| e.to_string())
}

/// Get functions and procedures in a schema
pub async fn get_schema_functions(
    connection_id: String,
    schema_name: String,
    state: &AppState,
) -> Result<Vec<FunctionInfo>, String> {
    if state.engine_of(&connection_id) == crate::models::Engine::Duckdb {
        return super::duck::functions(connection_id, schema_name, state).await;
    }
    let pool = state.require_pool(&connection_id)?;

    postgres::get_schema_functions(&pool, &schema_name)
        .await
        .map_err(|e| e.to_string())
}

