import 'dart:async';

import 'package:flutter/material.dart';

import '../models/help_center/help_message.dart';
import '../utils/app_feedback.dart';
import '../utils/app_session.dart';
import '../utils/service_locator.dart';

/// The conversation of one support ticket.
class TicketThreadScreen extends StatefulWidget {
  final int ticketId;
  final int conversationId;
  final bool closed;
  const TicketThreadScreen({super.key, required this.ticketId, required this.conversationId, required this.closed});

  @override
  State<TicketThreadScreen> createState() => _TicketThreadScreenState();
}

class _TicketThreadScreenState extends State<TicketThreadScreen> {
  final _text = TextEditingController();
  List<HelpMessage> _messages = [];
  bool _loading = true;
  bool _sending = false;
  String? _error;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _load();
    _timer = Timer.periodic(const Duration(seconds: 10), (_) => _load());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _text.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      // Newest first from the server, so long threads show the latest messages.
      final page = await ServiceLocator.helpCenterService.getMessages(widget.conversationId, limit: 100, sortOrder: 'desc');
      if (!mounted) return;
      setState(() {
        _messages = page.data;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = AppFeedback.friendlyMessage(e);
      });
    }
  }

  Future<void> _send() async {
    final content = _text.text.trim();
    if (content.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      await ServiceLocator.helpCenterService.sendTicketMessage(widget.ticketId, content);
      _text.clear();
      await _load();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(AppFeedback.friendlyMessage(e))));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final myId = AppSession.instance.userId;
    return Scaffold(
      appBar: AppBar(title: Text('Ticket #${widget.ticketId}')),
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _messages.isEmpty
                    ? Center(child: Text(_error ?? 'No messages yet.'))
                    : ListView.builder(
                        reverse: true,
                        padding: const EdgeInsets.all(16),
                        itemCount: _messages.length,
                        itemBuilder: (_, i) {
                          final m = _messages[i];
                          final mine = m.isMine(myId);
                          return Align(
                            alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
                            child: Container(
                              margin: const EdgeInsets.only(bottom: 8),
                              padding: const EdgeInsets.all(12),
                              constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.75),
                              decoration: BoxDecoration(
                                color: mine ? const Color(0xFFFCE4EA) : Colors.white,
                                border: Border.all(color: const Color(0xFFF2B5C6)),
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                if (!mine)
                                  const Text('Support', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700)),
                                Text(m.content, style: const TextStyle(color: Colors.black87)),
                              ]),
                            ),
                          );
                        },
                      ),
          ),
          if (widget.closed)
            const Padding(padding: EdgeInsets.all(16), child: Text('This ticket is closed.'))
          else
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 4, 8),
              child: Row(children: [
                Expanded(
                  child: TextField(
                    controller: _text,
                    maxLength: 2000,
                    minLines: 1,
                    maxLines: 4,
                    decoration: const InputDecoration(hintText: 'Write a message', counterText: ''),
                  ),
                ),
                IconButton(onPressed: _sending ? null : _send, icon: const Icon(Icons.send)),
              ]),
            ),
        ]),
      ),
    );
  }
}
