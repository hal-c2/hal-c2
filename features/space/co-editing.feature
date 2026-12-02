# Sources:
#   https://github.com/hal-c2/hal-c2/issues/1972 (people and agents co-edit Space pages)
#   packages/contracts/src/space.ts (a block's revision and conflict,
#     space.block.update's baseRevision and baseText, space.block.resolveConflict)
#   apps/server-ex/lib/hal_c2/space/merge.ex (the three-way merge of one block's words)
#   apps/server-ex/lib/hal_c2/space/blocks.ex (HalC2.Space.Blocks.edit/4)
#   apps/server-ex/priv/mcp_tools.json (hal_c2_page_block_update)

Feature: People and agents write the same block at the same time
  A person typing in a block and an agent editing it from what it read earlier
  must not overwrite each other. An edit names the revision and words it was
  made from: words only one side changed both survive, and words both sides
  changed are kept on the block as a conflict for the person to settle, never
  written over what the page says. Only a person settles it: an agent's later
  edit that lands writes its words and leaves the conflict waiting. An agent's edit also says where it came
  from and summarises itself beside the block it wrote.

  @mc
  Rule: Concurrent edits to one block

    Background:
      Given a connected environment with the thread "Work" in the project "shop"
      And the Space "Research" with the page "Roadmap"
      And "Roadmap" has the blocks "The quick brown fox jumps"

    Scenario: Edits to different words of one block both survive
      Given the user and the agent in "Work" have both read the block "The quick brown fox jumps"
      When the user changes what they read to "The quick red fox jumps"
      And the agent in "Work" changes what it read to "The quick brown fox leaps", summarised as "Tightened the verb"
      Then the blocks of "Roadmap" read "The quick red fox leaps"
      And the block "The quick red fox leaps" says its last edit was an agent's, summarised as "Tightened the verb"

    Scenario: Words both sides changed are kept, not overwritten, and the agent is told not to retry
      Given the user and the agent in "Work" have both read the block "The quick brown fox jumps"
      When the user changes what they read to "The quick red fox jumps"
      And the agent in "Work" changes what it read to "The quick grey fox jumps", summarised as "Recoloured the fox"
      Then the agent is told of a conflict it must not retry
      And the blocks of "Roadmap" read "The quick red fox jumps"
      And the block "The quick red fox jumps" carries a conflict proposing "The quick grey fox jumps"

    Scenario: The person settles a conflict with the agent's words
      Given the user and the agent in "Work" have both read the block "The quick brown fox jumps"
      When the user changes what they read to "The quick red fox jumps"
      And the agent in "Work" changes what it read to "The quick grey fox jumps", summarised as "Recoloured the fox"
      And the user settles the conflict on "The quick red fox jumps" with "The quick grey fox jumps"
      Then the blocks of "Roadmap" read "The quick grey fox jumps"
      And the block "The quick grey fox jumps" carries no conflict

    Scenario: The person settles a conflict by keeping their own words
      Given the user and the agent in "Work" have both read the block "The quick brown fox jumps"
      When the user changes what they read to "The quick red fox jumps"
      And the agent in "Work" changes what it read to "The quick grey fox jumps", summarised as "Recoloured the fox"
      And the user settles the conflict on "The quick red fox jumps" keeping its words
      Then the blocks of "Roadmap" read "The quick red fox jumps"
      And the block "The quick red fox jumps" carries no conflict

    Scenario: An agent's edit that lands leaves a waiting conflict for the person
      Given the user and the agent in "Work" have both read the block "The quick brown fox jumps"
      When the user changes what they read to "The quick red fox jumps"
      And the agent in "Work" changes what it read to "The quick grey fox jumps", summarised as "Recoloured the fox"
      And the agent in "Work" changes what it read to "The quick brown fox leaps", summarised as "Tightened the verb"
      Then the blocks of "Roadmap" read "The quick red fox leaps"
      And the block "The quick red fox leaps" still carries the conflict proposing "The quick grey fox jumps"

    Scenario: The person's own edit of the block settles a waiting conflict
      Given the user and the agent in "Work" have both read the block "The quick brown fox jumps"
      When the user changes what they read to "The quick red fox jumps"
      And the agent in "Work" changes what it read to "The quick grey fox jumps", summarised as "Recoloured the fox"
      And the user changes the block "The quick red fox jumps" to "The quick grey fox jumps"
      Then the blocks of "Roadmap" read "The quick grey fox jumps"
      And the block "The quick grey fox jumps" carries no conflict

    Scenario: An edit from an old revision without its words does not overwrite
      Given the user and the agent in "Work" have both read the block "The quick brown fox jumps"
      When the user changes what they read to "The quick red fox jumps"
      And the agent in "Work" changes what it read to "Something else entirely" without the words it read
      Then the agent is told of a conflict it must not retry
      And the blocks of "Roadmap" read "The quick red fox jumps"

    Scenario: An edit that names no revision still writes, as older clients do
      When the user changes the block "The quick brown fox jumps" to "Rewritten outright"
      Then the blocks of "Roadmap" read "Rewritten outright"

  @desktop @mobile @tui @backlog-desktop @backlog-mobile @backlog-tui
  Rule: What a reader of the page sees

    Background:
      Given a connected environment with the thread "Work" in the project "shop"
      And the Space "Research" with the page "Roadmap"
      And "Roadmap" has the blocks "The quick brown fox jumps"

    Scenario: A conflict shows beside its block with both versions
      Given the user and the agent in "Work" have both read the block "The quick brown fox jumps"
      When the user changes what they read to "The quick red fox jumps"
      And the agent in "Work" changes what it read to "The quick grey fox jumps", summarised as "Recoloured the fox"
      Then the page shows the conflict on "The quick red fox jumps" proposing "The quick grey fox jumps"
      And the page offers to keep "The quick red fox jumps" or take "The quick grey fox jumps"

    Scenario: An agent's summary shows beside the block it wrote
      Given the user and the agent in "Work" have both read the block "The quick brown fox jumps"
      When the agent in "Work" changes what it read to "The quick brown fox leaps", summarised as "Tightened the verb"
      Then the page shows "Tightened the verb" beside the block "The quick brown fox leaps"
