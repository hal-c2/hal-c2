defmodule HalC2.Test.OlderClient do
  @moduledoc """
  What a client from before Delete branch makes of a pull request's detail. It knows the
  action names below and no other, and a list with another name in it fails the whole
  detail (`PullRequestAction` in `packages/contracts/src/pullRequest.ts`), so a newer
  action is offered in a field of its own.
  """

  @actions ~w(merge ready draft close reopen update-branch enable-auto-merge disable-auto-merge
              revert approve-workflows allow-maintainer-edits stop-maintainer-edits)

  @doc "The names in `offers`, capabilities or a viewer's permissions, that it does not know."
  def unknown_actions(offers), do: offers["actions"] -- @actions
end
