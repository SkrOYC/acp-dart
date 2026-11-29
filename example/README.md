# Run your first ACP session

In this tutorial, you'll run a Dart client that starts an Agent Client Protocol (ACP) agent as a subprocess. You'll watch the client open a session, send a prompt, and wait for you to approve a simulated tool call.

Open a terminal in a new directory under your home directory. Use Dart SDK 3.9.2 or later in the 3.x series, with `dart` on your `PATH` so the client can start the agent.

1. Download the example and its dependencies by unpacking the package.

   ```sh
   dart pub unpack acp_dart
   ```

   Run the `cd` command on the `To explore type:` line to enter the unpacked package directory.

2. Start the client from that directory.

   ```sh
   dart run example/client.dart
   ```

   Look for `Connected to agent (protocol v1)` and `Created session` followed by a session ID. The client then sends `Hello, agent!` and prints updates as they arrive.

3. When `Choose an option` appears, enter `1` and press Enter to select `Allow this change`. The client sends your selection to the agent, which finishes the turn.

   Look for `Agent completed with stop reason: StopReason.endTurn`. You've completed one prompt in an ACP session and seen the agent pause for your permission during the turn.

To follow the messages in code, look for the calls to `initialize`, `newSession`, and `prompt`. [Client source](client.dart)

To see the other side of the conversation, find where the agent sends session updates and requests permission. [Agent source](agent.dart)
