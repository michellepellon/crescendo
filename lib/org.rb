# ABOUTME: The organization tree: reading it, placing units in it, and moving them.
# ABOUTME: org_placements is the source of truth; the path and depth columns are its cache.

# frozen_string_literal: true

require 'date'
require 'securerandom'

require_relative 'store'

# Organization > Area > Market.
#
# TWO STORES, ONE TRUTH. `org_placements` records where a subject sat and when.
# `org_units.parent_id`, `.path` and `.depth` are a cache of the currently-open
# placement, and exist so that "every clinic under this area" is a prefix scan
# rather than a recursive walk -- which matters because scoped authorization
# will put that predicate on every list query.
#
# The cache is only defensible because it has exactly ONE writer: every mutation
# in this module goes through `place!`, which writes both stores inside one
# transaction. Nothing else may write parent_id, path or depth. `v_org_integrity`
# proves the two agree, in both directions.
#
# DEPTH IS FIXED BY TYPE. A unit's depth comes from its type, not from where it
# happens to sit, so a move never changes depth -- an Area is always at depth 1
# whichever Organization it hangs under. That single invariant is what keeps
# moves cheap: no descendant's depth ever changes either, only its path prefix.
module Org
  UNIT_COLUMNS = %i[
    id unit_type name code parent_id path depth is_root retired_at
    created_at updated_at version
  ].freeze

  TYPE_COLUMNS = %i[
    code label description display_order depth
    is_root requires_parent can_contain_units can_contain_clinics
    allows_leader counts_toward_rollup is_scope_assignable retired_at
  ].freeze

  PLACEMENT_COLUMNS = %i[
    id subject_kind subject_id parent_id effective_from effective_to
    recorded_at recorded_by superseded_at superseded_by note
  ].freeze

  UNIT_SELECT = UNIT_COLUMNS.join(', ')
  TYPE_SELECT = TYPE_COLUMNS.join(', ')
  PLACEMENT_SELECT = PLACEMENT_COLUMNS.join(', ')

  SEPARATOR = '/'

  # A placement's interval is half-open, [from, to), so consecutive placements
  # share a boundary date without both being current on it. Written once here
  # because every temporal read must use the same predicate or the boundary
  # behaves differently depending on which query you asked.
  CURRENT = 'superseded_at IS NULL AND effective_to IS NULL'
  AS_OF = 'superseded_at IS NULL AND effective_from <= ? AND (effective_to IS NULL OR effective_to > ?)'

  class Error < StandardError; end

  # The move would put a unit inside its own subtree.
  #
  # UNREACHABLE TODAY, and kept anyway. Depth is fixed by type and every type
  # sits at a distinct depth, so a descendant is always DEEPER than its ancestor
  # and can never be the "exactly one level up" parent that resolve_parent!
  # demands -- WrongDepth rejects every cycle before this can be raised.
  #
  # It stops being unreachable the moment two types share a depth, which is one
  # row in org_unit_types away. An unguarded subtree move is not a mistake worth
  # discovering in production, so the guard stays and the test asserts the
  # refusal rather than which exception carries it.
  class Cycle < Error; end

  # The proposed parent is not exactly one level above the subject's type.
  class WrongDepth < Error; end

  # A move was asked to take effect on or before the day the current placement
  # began. Its own class because the remedy is a different operation, not a
  # different argument -- see move! for why.
  class NotAMove < Error; end

  module_function

  # ---------------------------------------------------------------------------
  # Reference data
  # ---------------------------------------------------------------------------

  def types(include_retired: false)
    sql = +"SELECT #{TYPE_SELECT} FROM org_unit_types"
    sql << ' WHERE retired_at IS NULL' unless include_retired
    sql << ' ORDER BY display_order'
    Store.with { |con| Store.rows(con.query(sql), TYPE_COLUMNS) }
  end

  def find_type(code, con: nil)
    query(con, "SELECT #{TYPE_SELECT} FROM org_unit_types WHERE code = ?", code, columns: TYPE_COLUMNS).first
  end

  # ---------------------------------------------------------------------------
  # Reading the tree
  # ---------------------------------------------------------------------------

  def find(id, con: nil)
    query(con, "SELECT #{UNIT_SELECT} FROM org_units WHERE id = ?", id).first
  end

  def root(con: nil)
    query(con, "SELECT #{UNIT_SELECT} FROM org_units WHERE is_root").first
  end

  # Every unit, in tree order. Ordering by path rather than by name puts each
  # unit directly after its parent and before its siblings' subtrees, which is
  # the order anything rendering a tree wants and costs nothing to produce.
  def all(include_retired: false, con: nil)
    sql = +"SELECT #{UNIT_SELECT} FROM org_units"
    sql << ' WHERE retired_at IS NULL' unless include_retired
    sql << ' ORDER BY path'
    query(con, sql)
  end

  def children(id, include_retired: false, con: nil)
    sql = +"SELECT #{UNIT_SELECT} FROM org_units WHERE parent_id = ?"
    sql << ' AND retired_at IS NULL' unless include_retired
    sql << ' ORDER BY name'
    query(con, sql, id)
  end

  # The unit and everything beneath it.
  #
  # The prefix INCLUDES the unit itself, because `%` also matches the empty
  # string. That is what a scope wants: someone scoped to a market can see the
  # market. Note the path already ends in a separator, so appending another
  # would produce a doubled delimiter that matches nothing at all.
  def subtree(id, include_retired: false, con: nil)
    unit = find(id, con: con)
    return [] if unit.nil?

    sql = +"SELECT #{UNIT_SELECT} FROM org_units WHERE path LIKE ? || '%'"
    sql << ' AND retired_at IS NULL' unless include_retired
    sql << ' ORDER BY path'
    query(con, sql, unit[:path])
  end

  # Root first, subject last. Read straight off the path rather than walked,
  # because the path is exactly this list.
  def ancestors(id, con: nil)
    unit = find(id, con: con)
    return [] if unit.nil?

    ids = path_ids(unit[:path])
    return [] if ids.empty?

    placeholders = Array.new(ids.length, '?').join(', ')
    found = query(con, "SELECT #{UNIT_SELECT} FROM org_units WHERE id IN (#{placeholders})", *ids)
    by_id = found.to_h { |row| [row[:id], row] }
    ids.filter_map { |unit_id| by_id[unit_id] }
  end

  # Clinics hang off whichever level says it can hold them, so this is a query
  # rather than a hardcoded 'market'.
  def clinic_bearing_types = types(include_retired: true).select { |type| type[:can_contain_clinics] }

  # ---------------------------------------------------------------------------
  # Reading history
  # ---------------------------------------------------------------------------

  def placements(subject_id, include_superseded: false, con: nil)
    sql = +"SELECT #{PLACEMENT_SELECT} FROM org_placements WHERE subject_id = ?"
    sql << ' AND superseded_at IS NULL' unless include_superseded
    sql << ' ORDER BY effective_from, recorded_at'
    query(con, sql, subject_id, columns: PLACEMENT_COLUMNS)
  end

  def current_placement(subject_id, con: nil)
    query(con, "SELECT #{PLACEMENT_SELECT} FROM org_placements WHERE subject_id = ? AND #{CURRENT}",
          subject_id, columns: PLACEMENT_COLUMNS).first
  end

  # Which parent a subject sat under on a given date. This is the question the
  # whole temporal design exists to answer, and it is one row.
  def parent_as_of(subject_id, date, con: nil)
    query(con,
          "SELECT #{PLACEMENT_SELECT} FROM org_placements WHERE subject_id = ? AND #{AS_OF} " \
          'ORDER BY recorded_at DESC',
          subject_id, date, date, columns: PLACEMENT_COLUMNS).first&.fetch(:parent_id)
  end

  # The ancestor chain as it stood on a date, root first.
  #
  # Walked through placements rather than read off a path, because a path is a
  # current-state artifact: each edge in a chain has its own validity interval,
  # so the path valid on a date is the composition of edges valid on it and no
  # single stored string can hold that. The walk is bounded by the tree's depth,
  # which is three, so this is a handful of single-row lookups rather than a
  # recursion worth optimising.
  def ancestors_as_of(subject_id, date, con: nil)
    chain = []
    cursor = parent_as_of(subject_id, date, con: con)

    while cursor
      break if chain.any? { |unit| unit[:id] == cursor } # a historical cycle; stop rather than spin

      unit = find(cursor, con: con)
      break if unit.nil?

      chain.unshift(unit)
      cursor = parent_as_of(cursor, date, con: con)
    end

    chain
  end

  # ---------------------------------------------------------------------------
  # Writing
  # ---------------------------------------------------------------------------

  # Creates a unit and its opening placement, together.
  #
  # There is no code path that writes one without the other: a unit with no
  # placement is a cache entry with no source, which `v_org_integrity` reports
  # and nothing can repair automatically because the truth was never recorded.
  def create!(unit_type:, name:, parent_id:, effective_from: Date.today, code: nil,
              recorded_by: nil, id: SecureRandom.uuid_v7, now: Time.now.utc)
    Store.transaction do |con|
      type = find_type(unit_type, con: con) or raise Error, "unknown unit type: #{unit_type}"
      parent = resolve_parent!(type, parent_id, con: con)

      path = "#{parent ? parent[:path] : SEPARATOR}#{id}#{SEPARATOR}"

      # Arguments on one line: a heredoc's body starts at the next line, so an
      # argument list continued below the marker is swallowed as SQL.
      insert = "INSERT INTO org_units (#{UNIT_SELECT}) VALUES (?,?,?,?,?,?,?,?,NULL,?,?,1)"
      con.query(insert, id, unit_type, name.to_s.strip, code, parent_id, path,
                type[:depth], (type[:is_root] ? true : nil), now, now)

      insert_placement(con, subject_id: id, parent_id: parent_id, effective_from: effective_from,
                       recorded_by: recorded_by, now: now)
      find(id, con: con)
    end
  end

  # Moves a unit to a new parent, effective from a date.
  #
  # Closes the open placement, opens the next, and rewrites the subtree's path
  # prefixes, in one transaction. Depth never changes -- see the module comment --
  # so no descendant's depth is touched, only the leading segment of its path.
  def move!(id, new_parent_id, effective_from: Date.today, recorded_by: nil, now: Time.now.utc)
    Store.transaction do |con|
      unit = find(id, con: con) or raise Error, "unknown unit: #{id}"
      type = find_type(unit[:unit_type], con: con)
      parent = resolve_parent!(type, new_parent_id, con: con)

      # A unit cannot move inside its own subtree. Checked against the path,
      # which is exactly the ancestor list. See the Cycle class above for why
      # this cannot currently fire and is kept regardless.
      if parent && parent[:path].start_with?(unit[:path])
        raise Cycle, 'a unit cannot be moved beneath itself'
      end

      # A move on or before the day the current placement began would close that
      # placement into a zero-length interval, and a zero-length half-open
      # interval covers no dates at all -- so history would claim the unit was
      # never under its previous parent.
      #
      # That is not a move. If it never operated under the old parent, the
      # original placement was recorded WRONGLY, and the operation that says so
      # is a correction: it tombstones the wrong assertion and keeps both, which
      # is exactly the distinction org_placements exists to preserve. Refusing
      # here and naming the alternative keeps the two from blurring.
      current = current_placement(id, con: con)
      if current && effective_from <= current[:effective_from]
        raise NotAMove,
              "this unit has been under its current parent since #{current[:effective_from]}, so a move " \
              "effective #{effective_from} would erase that period rather than end it. Correct the " \
              'placement instead if it was recorded wrongly.'
      end

      old_path = unit[:path]
      new_path = "#{parent ? parent[:path] : SEPARATOR}#{id}#{SEPARATOR}"

      if old_path != new_path
        # Descendants first, while the old prefix is still there to match on.
        # Rebuilt by substring rather than replace(), which would rewrite every
        # occurrence of the prefix rather than only the leading one.
        con.query(<<~SQL, new_path, old_path.length, old_path, id)
          UPDATE org_units SET path = ? || substr(path, ? + 1)
          WHERE path LIKE ? || '%' AND id <> ?
        SQL

        con.query('UPDATE org_units SET parent_id = ?, path = ?, updated_at = ?, version = version + 1 WHERE id = ?',
                  new_parent_id, new_path, now, id)
      end

      close_placement(con, id, effective_from)
      insert_placement(con, subject_id: id, parent_id: new_parent_id, effective_from: effective_from,
                            recorded_by: recorded_by, now: now)
      find(id, con: con)
    end
  end

  # Corrects a placement that was recorded wrongly.
  #
  # The wrong row is tombstoned rather than edited, so the record keeps both what
  # was believed and what it was corrected to. The cache is then rebuilt for the
  # affected subtree in the same transaction, because a correction that leaves
  # the derived columns describing the superseded truth is worse than no
  # correction at all.
  def correct_placement!(placement_id, parent_id:, note:, effective_from: nil, effective_to: nil,
                         recorded_by: nil, now: Time.now.utc)
    raise Error, 'a correction must say why' if note.to_s.strip.empty?

    Store.transaction do |con|
      wrong = query(con, "SELECT #{PLACEMENT_SELECT} FROM org_placements WHERE id = ?",
                    placement_id, columns: PLACEMENT_COLUMNS).first
      raise Error, "unknown placement: #{placement_id}" if wrong.nil?
      raise Error, 'that placement has already been corrected' unless wrong[:superseded_at].nil?

      replacement = SecureRandom.uuid_v7
      con.query(<<~SQL, now, replacement, note.to_s.strip, placement_id)
        UPDATE org_placements SET superseded_at = ?, superseded_by = ?, note = ? WHERE id = ?
      SQL

      insert_placement(con, id: replacement, subject_id: wrong[:subject_id], parent_id: parent_id,
                            effective_from: effective_from || wrong[:effective_from],
                            effective_to: effective_to || wrong[:effective_to],
                            recorded_by: recorded_by, now: now)

      rebuild_cache!(con: con, now: now)
      current_placement(wrong[:subject_id], con: con)
    end
  end

  # Renaming only. Structure never moves through here -- that is move!'s job,
  # and keeping them apart is what keeps parent_id single-writer.
  def rename!(id, name:, code: nil, now: Time.now.utc)
    Store.with do |con|
      con.query('UPDATE org_units SET name = ?, code = ?, updated_at = ?, version = version + 1 WHERE id = ?',
                name.to_s.strip, code, now, id)
    end
    find(id)
  end

  def retire!(id, now: Time.now.utc)
    Store.with do |con|
      con.query('UPDATE org_units SET retired_at = ?, updated_at = ?, version = version + 1 WHERE id = ?',
                now, now, id)
    end
    find(id)
  end

  # ---------------------------------------------------------------------------
  # The cache
  # ---------------------------------------------------------------------------

  # Recomputes parent_id, path and depth for every unit from the currently-open
  # placements. Idempotent, and the repair for any disagreement `v_org_integrity`
  # reports: placements win, always.
  #
  # Walks level by level rather than recursively, because a unit's path is its
  # parent's path plus its own id, so a parent must be correct before its
  # children are computed. Bounded by the tree's depth.
  def rebuild_cache!(con: nil, now: Time.now.utc)
    run = lambda do |connection|
      current = query(connection, "SELECT #{PLACEMENT_SELECT} FROM org_placements WHERE #{CURRENT}",
                      columns: PLACEMENT_COLUMNS)
                .to_h { |row| [row[:subject_id], row[:parent_id]] }

      types_by_code = query(connection, "SELECT #{TYPE_SELECT} FROM org_unit_types", columns: TYPE_COLUMNS)
                      .to_h { |row| [row[:code], row] }

      units = query(connection, "SELECT #{UNIT_SELECT} FROM org_units")
      paths = {}

      # Deepest possible chain is the number of units, which also terminates a
      # cycle rather than looping on it.
      units.length.succ.times do
        progressed = false
        units.each do |unit|
          next if paths.key?(unit[:id])

          parent_id = current[unit[:id]]
          if parent_id.nil?
            paths[unit[:id]] = "#{SEPARATOR}#{unit[:id]}#{SEPARATOR}"
          elsif paths.key?(parent_id)
            paths[unit[:id]] = "#{paths[parent_id]}#{unit[:id]}#{SEPARATOR}"
          else
            next
          end
          progressed = true
        end
        break unless progressed
      end

      units.each do |unit|
        path = paths[unit[:id]]
        next if path.nil? # unreachable from a root; v_org_integrity reports it

        depth = types_by_code.dig(unit[:unit_type], :depth) || unit[:depth]
        parent_id = current[unit[:id]]
        next if unit[:path] == path && unit[:parent_id] == parent_id && unit[:depth] == depth

        connection.query(<<~SQL, parent_id, path, depth, now, unit[:id])
          UPDATE org_units SET parent_id = ?, path = ?, depth = ?, updated_at = ?, version = version + 1
          WHERE id = ?
        SQL
      end
      paths.length
    end

    con ? run.call(con) : Store.transaction { |connection| run.call(connection) }
  end

  # ---------------------------------------------------------------------------

  # A parent must be exactly one level above the subject's type. Depth is fixed
  # by type, so this is the only structural question a move can get wrong, and
  # it is why a move never has to touch any descendant's depth.
  def resolve_parent!(type, parent_id, con: nil)
    if type[:is_root]
      raise Error, 'the root has no parent' unless parent_id.nil?

      return nil
    end

    raise Error, "a #{type[:code]} requires a parent" if parent_id.nil?

    parent = find(parent_id, con: con)
    raise Error, "unknown parent: #{parent_id}" if parent.nil?

    unless parent[:depth] == type[:depth] - 1
      raise WrongDepth,
            "a #{type[:code]} sits at depth #{type[:depth]}, so its parent must be at " \
            "#{type[:depth] - 1}, but #{parent_id} is at #{parent[:depth]}"
    end

    parent
  end

  def insert_placement(con, subject_id:, parent_id:, effective_from:, now:, effective_to: nil,
                       recorded_by: nil, id: SecureRandom.uuid_v7, kind: 'org_unit')
    con.query(<<~SQL, id, kind, subject_id, parent_id, effective_from, effective_to, now, recorded_by)
      INSERT INTO org_placements (#{PLACEMENT_SELECT})
      VALUES (?,?,?,?,?,?,?,?,NULL,NULL,NULL)
    SQL
    id
  end

  # Closes the open placement at the date the next one begins. Half-open
  # intervals mean the boundary date belongs to the new placement, so no date is
  # ever covered twice.
  def close_placement(con, subject_id, effective_to)
    con.query("UPDATE org_placements SET effective_to = ? WHERE subject_id = ? AND #{CURRENT}",
              effective_to, subject_id)
  end

  def path_ids(path) = path.to_s.split(SEPARATOR).reject(&:empty?)

  # Runs on the caller's connection when inside a transaction, or checks one out
  # when not. Without this every read helper would need two versions.
  def query(con, sql, *args, columns: UNIT_COLUMNS)
    if con
      Store.rows(con.query(sql, *args), columns)
    else
      Store.with { |connection| Store.rows(connection.query(sql, *args), columns) }
    end
  end
end
