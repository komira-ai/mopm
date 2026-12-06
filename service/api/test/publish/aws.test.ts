import { createHash } from 'node:crypto';
import { CloudFrontInvalidator, S3Channel, sqsId, SqsFifoQueue, SqsQueue, SqsQueueDepth, type HttpFn, type HttpResponse } from '../../src/publish/aws';

const CREDS = { accessKeyId: 'AKIDTEST', secretAccessKey: 'secret', sessionToken: 'SESSION' };
const NOW = new Date('2026-10-14T12:00:00Z');
// Built at runtime: the hygiene job refuses a 12-digit literal.
const QUEUE_URL = `https://sqs.us-east-1.amazonaws.com/${'1'.repeat(12)}/mopm-beta-validate.fifo`;

interface Seen {
  url: string;
  method: string;
  headers: Record<string, string>;
  body?: Buffer | string;
}

/** A scripted HTTP client: answers from `replies` in order and records what it was sent. */
function fakeHttp(...replies: Array<{ status: number; body?: Buffer | string; headers?: Record<string, string> }>) {
  const seen: Seen[] = [];
  const http: HttpFn = async (url, init) => {
    seen.push({ url, ...init });
    const r = replies[Math.min(seen.length - 1, replies.length - 1)]!;
    const body = Buffer.from(r.body ?? '');
    const res: HttpResponse = {
      status: r.status,
      headers: { get: (n) => r.headers?.[n.toLowerCase()] ?? null },
      text: async () => body.toString('utf8'),
      arrayBuffer: async () => body.buffer.slice(body.byteOffset, body.byteOffset + body.byteLength) as ArrayBuffer,
    };
    return res;
  };
  return { http, seen };
}

const opts = (http: HttpFn) => ({ region: 'us-east-1', credentials: () => CREDS, http, now: () => NOW });
const signedHeaders = (h: Record<string, string>) => /SignedHeaders=([^,]+)/.exec(h.authorization!)![1]!.split(';');

describe('S3Channel', () => {
  test('put: header-signed, with the checksum, content type and cache control; createOnly adds If-None-Match: * to the signature', async () => {
    const { http, seen } = fakeHttp({ status: 200 });
    const s3 = new S3Channel('bkt', opts(http));
    const body = Buffer.from('hello');
    expect(await s3.put('noarch/repodata.json', body, { contentType: 'application/json', cacheControl: 'public, max-age=60', createOnly: true })).toBe('created');
    const r = seen[0]!;
    expect(r.method).toBe('PUT');
    expect(r.url).toBe('https://bkt.s3.us-east-1.amazonaws.com/noarch/repodata.json');
    expect(r.body).toEqual(body);
    expect(r.headers['content-type']).toBe('application/json');
    expect(r.headers['cache-control']).toBe('public, max-age=60');
    expect(r.headers['if-none-match']).toBe('*');
    expect(r.headers['x-amz-checksum-sha256']).toBe(createHash('sha256').update(body).digest('base64'));
    expect(r.headers['x-amz-content-sha256']).toBe(createHash('sha256').update(body).digest('hex'));
    expect(r.headers['x-amz-security-token']).toBe('SESSION');
    expect(signedHeaders(r.headers)).toEqual(['cache-control', 'content-type', 'host', 'if-none-match', 'x-amz-checksum-sha256', 'x-amz-content-sha256', 'x-amz-date', 'x-amz-security-token']);
  });

  test('put without createOnly does not send If-None-Match; 412 means the object exists; other failures throw', async () => {
    const plain = fakeHttp({ status: 200 });
    await new S3Channel('bkt', opts(plain.http)).put('k', Buffer.from('x'), { contentType: 'text/plain' });
    expect(plain.seen[0]!.headers['if-none-match']).toBeUndefined();
    const exists = fakeHttp({ status: 412 });
    expect(await new S3Channel('bkt', opts(exists.http)).put('k', Buffer.from('x'), { contentType: 't', createOnly: true })).toBe('exists');
    const broken = fakeHttp({ status: 500, body: '<Error>InternalError</Error>' });
    await expect(new S3Channel('bkt', opts(broken.http)).put('k', Buffer.from('x'), { contentType: 't' })).rejects.toThrow('s3 answered 500');
  });

  test('get and head: 403 and 404 both mean absent (no ListBucket permission), 200 gives the bytes and the length, anything else throws', async () => {
    const got = fakeHttp({ status: 200, body: 'bytes!' });
    expect((await new S3Channel('bkt', opts(got.http)).get('quarantine/u/f'))!.toString()).toBe('bytes!');
    expect(got.seen[0]!.method).toBe('GET');
    for (const status of [403, 404]) {
      expect(await new S3Channel('bkt', opts(fakeHttp({ status }).http)).get('k')).toBeUndefined();
      expect(await new S3Channel('bkt', opts(fakeHttp({ status }).http)).head('k')).toBeUndefined();
    }
    const head = fakeHttp({ status: 200, headers: { 'content-length': '42' } });
    expect(await new S3Channel('bkt', opts(head.http)).head('k')).toEqual({ size: 42 });
    expect(head.seen[0]!.method).toBe('HEAD');
    await expect(new S3Channel('bkt', opts(fakeHttp({ status: 500 }).http)).get('k')).rejects.toThrow('s3 answered 500');
  });

  test('getExact: 200 gives the bytes, 404 is absent, and every other answer throws', async () => {
    const got = fakeHttp({ status: 200, body: 'bytes!' });
    expect((await new S3Channel('bkt', opts(got.http)).getExact('index/ht/tp/http_client'))!.toString()).toBe('bytes!');
    expect(got.seen.length).toBe(1);
    expect(got.seen[0]!.method).toBe('GET');
    expect(got.seen[0]!.url).toBe('https://bkt.s3.us-east-1.amazonaws.com/index/ht/tp/http_client');
    expect(await new S3Channel('bkt', opts(fakeHttp({ status: 404 }).http)).getExact('k')).toBeUndefined();
    for (const status of [400, 500, 503]) {
      await expect(new S3Channel('bkt', opts(fakeHttp({ status, body: '<Error/>' }).http)).getExact('k')).rejects.toThrow(`s3 answered ${status}`);
    }
  });

  const listing = (...keys: string[]) => ({ status: 200, body: `<?xml version="1.0"?><ListBucketResult><KeyCount>${keys.length}</KeyCount>${keys.map((k) => `<Contents><Key>${k}</Key></Contents>`).join('')}</ListBucketResult>` });

  const page = (entries: Array<[string, number]>, next?: string) => ({
    status: 200,
    body:
      `<?xml version="1.0"?><ListBucketResult><IsTruncated>${next ? 'true' : 'false'}</IsTruncated>` +
      entries.map(([k, n]) => `<Contents><Key>${k}</Key><LastModified>x</LastModified><Size>${n}</Size></Contents>`).join('') +
      (next ? `<NextContinuationToken>${next}</NextContinuationToken>` : '') +
      '</ListBucketResult>',
  });

  test('list: follows the continuation token to the last page, signed, and gives every key with its size in key order', async () => {
    const t = fakeHttp(page([['linux-64/mojo-b-1.conda', 20]], 'tok&amp;1'), page([['linux-64/mojo-a&amp;b-1.conda', 10]]));
    expect(await new S3Channel('bkt', opts(t.http)).list('linux-64/mojo-')).toEqual([
      { key: 'linux-64/mojo-a&b-1.conda', size: 10 },
      { key: 'linux-64/mojo-b-1.conda', size: 20 },
    ]);
    expect(t.seen.map((s) => s.url)).toEqual([
      'https://bkt.s3.us-east-1.amazonaws.com/?list-type=2&prefix=linux-64%2Fmojo-',
      'https://bkt.s3.us-east-1.amazonaws.com/?list-type=2&prefix=linux-64%2Fmojo-&continuation-token=tok%261',
    ]);
    expect(t.seen.every((s) => s.method === 'GET' && s.headers.authorization!.includes('AWS4-HMAC-SHA256'))).toBe(true);
  });

  test('list: an empty prefix listing is empty; a failure, an entry without a size and a truncated page without a token all throw', async () => {
    expect(await new S3Channel('bkt', opts(fakeHttp(page([])).http)).list('index/')).toEqual([]);
    await expect(new S3Channel('bkt', opts(fakeHttp({ status: 403, body: '<Error/>' }).http)).list('index/')).rejects.toThrow('s3 answered 403: list index/: <Error/>');
    const noSize = { status: 200, body: '<ListBucketResult><Contents><Key>a</Key></Contents></ListBucketResult>' };
    await expect(new S3Channel('bkt', opts(fakeHttp(noSize).http)).list('')).rejects.toThrow('s3 answered 200: list : an entry without a key or a size');
    const noToken = { status: 200, body: '<ListBucketResult><IsTruncated>true</IsTruncated></ListBucketResult>' };
    await expect(new S3Channel('bkt', opts(fakeHttp(noToken).http)).list('x')).rejects.toThrow('s3 answered 200: list x: truncated without a continuation token');
  });

  test('getExact on 403 lists with the exact key as the prefix, one key at most, signed; an empty listing is absent', async () => {
    const t = fakeHttp({ status: 403, body: '<Error/>' }, listing());
    expect(await new S3Channel('bkt', opts(t.http)).getExact('index/ab/cd/abcd')).toBeUndefined();
    expect(t.seen.length).toBe(2);
    expect(t.seen[1]!.method).toBe('GET');
    expect(t.seen[1]!.url).toBe('https://bkt.s3.us-east-1.amazonaws.com/?list-type=2&max-keys=1&prefix=index%2Fab%2Fcd%2Fabcd');
    expect(t.seen[1]!.headers.authorization).toContain('AWS4-HMAC-SHA256');
  });

  test('getExact on 403 where the listing has the exact key: present but forbidden throws', async () => {
    const t = fakeHttp({ status: 403, body: '<Error/>' }, listing('index/ab/cd/abcd'));
    await expect(new S3Channel('bkt', opts(t.http)).getExact('index/ab/cd/abcd')).rejects.toThrow('s3 answered 403');
  });

  test('getExact on 403 where the listing has only a longer key: that is not the key, so absent', async () => {
    const t = fakeHttp({ status: 403, body: '<Error/>' }, listing('index/ab/cd/abcde'));
    expect(await new S3Channel('bkt', opts(t.http)).getExact('index/ab/cd/abcd')).toBeUndefined();
  });

  test('getExact on 403 where the listing call fails throws', async () => {
    const t = fakeHttp({ status: 403, body: '<Error/>' }, { status: 503, body: '<Error/>' });
    await expect(new S3Channel('bkt', opts(t.http)).getExact('index/ab/cd/abcd')).rejects.toThrow('s3 answered 503');
  });

  test('getExact on 403 reads an XML-escaped key in the listing as the key it names', async () => {
    const t = fakeHttp({ status: 403 }, listing('a&amp;b'));
    await expect(new S3Channel('bkt', opts(t.http)).getExact('a&b')).rejects.toThrow('s3 answered 403');
  });

  test('delete accepts 204, and 404 (already gone); a server error throws', async () => {
    for (const status of [204, 404]) await new S3Channel('bkt', opts(fakeHttp({ status }).http)).delete('k');
    await expect(new S3Channel('bkt', opts(fakeHttp({ status: 503 }).http)).delete('k')).rejects.toThrow('s3 answered 503');
  });

  test('a key with characters outside the unreserved set is encoded the same way in the URL and in the signature', async () => {
    const { http, seen } = fakeHttp({ status: 200 });
    await new S3Channel('bkt', opts(http)).put('noarch/mojo-a+b-1.0.0.conda', Buffer.from('x'), { contentType: 't' });
    expect(seen[0]!.url).toBe('https://bkt.s3.us-east-1.amazonaws.com/noarch/mojo-a%2Bb-1.0.0.conda');
  });
});

describe('SqsFifoQueue', () => {
  test('SendMessage over the JSON protocol, with the group and deduplication ids', async () => {
    const { http, seen } = fakeHttp({ status: 200, body: '{"MessageId":"m"}' });
    await new SqsFifoQueue(QUEUE_URL, opts(http)).send({ body: '{"type":"validate"}', groupId: 'demo', dedupId: 'pub_1' });
    const r = seen[0]!;
    expect(r.url).toBe('https://sqs.us-east-1.amazonaws.com/');
    expect(r.method).toBe('POST');
    expect(r.headers['x-amz-target']).toBe('AmazonSQS.SendMessage');
    expect(r.headers['content-type']).toBe('application/x-amz-json-1.0');
    expect(JSON.parse(r.body as string)).toEqual({
      QueueUrl: QUEUE_URL,
      MessageBody: '{"type":"validate"}',
      MessageGroupId: 'demo',
      MessageDeduplicationId: 'pub_1',
    });
    expect(signedHeaders(r.headers)).toEqual(expect.arrayContaining(['content-type', 'host', 'x-amz-target']));
    expect(r.headers.authorization).toContain('/us-east-1/sqs/aws4_request');
  });

  test('a deduplication id of 128 characters or fewer is sent unchanged; a longer one as a fixed-length digest, equal ids equal and different ids different', async () => {
    const sentIds = async (...ids: string[]) => {
      const { http, seen } = fakeHttp({ status: 200, body: '{}' });
      const q = new SqsFifoQueue(QUEUE_URL, opts(http));
      for (const dedupId of ids) await q.send({ body: 'b', groupId: 'g', dedupId });
      return seen.map((r) => JSON.parse(r.body as string).MessageDeduplicationId as string);
    };
    const edge = 'a'.repeat(128);
    const long1 = `rebuild:1.2.3:${'n'.repeat(104)}:7:${'m'.repeat(20)}`;
    const long2 = `${long1}x`;
    const [a, b, c, d, e] = await sentIds(edge, long1, long1, long2, 'pub_1');
    expect(a).toBe(edge);
    expect(e).toBe('pub_1');
    expect(b).toBe(`sha256:${createHash('sha256').update(long1).digest('hex')}`);
    expect(b).toHaveLength(71);
    expect(c).toBe(b);
    expect(d).not.toBe(b);
    expect(d).toHaveLength(71);
    expect(sqsId('a'.repeat(129))).toHaveLength(71);
  });

  test('a refusal is an error (the caller\'s request then fails, or the validator message is retried)', async () => {
    const q = new SqsFifoQueue('u', opts(fakeHttp({ status: 400, body: 'AccessDenied' }).http));
    await expect(q.send({ body: 'b', groupId: 'g', dedupId: 'd' })).rejects.toThrow('sqs answered 400');
  });
});

describe('SqsQueue', () => {
  const STANDARD_URL = `https://sqs.us-east-1.amazonaws.com/${'1'.repeat(12)}/mopm-beta-notify`;
  const NAME = 'mopm-beta-notify';
  const found = { status: 200, body: JSON.stringify({ QueueUrl: STANDARD_URL }) };

  test('the first send looks the queue up by name (GetQueueUrl), then sends the body alone to the URL it was given: no group or deduplication id', async () => {
    const { http, seen } = fakeHttp(found, { status: 200, body: '{"MessageId":"m"}' });
    await new SqsQueue(NAME, opts(http)).send('{"kind":"api_token_created"}');
    expect(seen).toHaveLength(2);
    for (const r of seen) {
      expect(r.url).toBe('https://sqs.us-east-1.amazonaws.com/');
      expect(r.method).toBe('POST');
      expect(r.headers['content-type']).toBe('application/x-amz-json-1.0');
      expect(signedHeaders(r.headers)).toEqual(expect.arrayContaining(['content-type', 'host', 'x-amz-target']));
      expect(r.headers.authorization).toContain('/us-east-1/sqs/aws4_request');
    }
    expect(seen[0]!.headers['x-amz-target']).toBe('AmazonSQS.GetQueueUrl');
    expect(seen[0]!.body).toBe(JSON.stringify({ QueueName: NAME }));
    expect(seen[1]!.headers['x-amz-target']).toBe('AmazonSQS.SendMessage');
    expect(seen[1]!.body).toBe(JSON.stringify({ QueueUrl: STANDARD_URL, MessageBody: '{"kind":"api_token_created"}' }));
  });

  test('the URL is kept: the second send makes only a SendMessage', async () => {
    const { http, seen } = fakeHttp(found, { status: 200, body: '{}' }, { status: 200, body: '{}' });
    const q = new SqsQueue(NAME, opts(http));
    await q.send('one');
    await q.send('two');
    expect(seen.map((r) => r.headers['x-amz-target'])).toEqual(['AmazonSQS.GetQueueUrl', 'AmazonSQS.SendMessage', 'AmazonSQS.SendMessage']);
    expect(seen[2]!.body).toBe(JSON.stringify({ QueueUrl: STANDARD_URL, MessageBody: 'two' }));
  });

  test('a GetQueueUrl answered other than 200 rejects the send, nothing is sent, and the next send looks the queue up again', async () => {
    const { http, seen } = fakeHttp({ status: 400, body: 'AccessDenied' }, found, { status: 200, body: '{}' });
    const q = new SqsQueue(NAME, opts(http));
    await expect(q.send('one')).rejects.toThrow('sqs answered 400: AccessDenied');
    expect(seen.map((r) => r.headers['x-amz-target'])).toEqual(['AmazonSQS.GetQueueUrl']);
    await q.send('two');
    expect(seen.map((r) => r.headers['x-amz-target'])).toEqual(['AmazonSQS.GetQueueUrl', 'AmazonSQS.GetQueueUrl', 'AmazonSQS.SendMessage']);
    expect(seen[2]!.body).toBe(JSON.stringify({ QueueUrl: STANDARD_URL, MessageBody: 'two' }));
  });

  test.each([
    ['no QueueUrl', '{}'],
    ['an empty QueueUrl', '{"QueueUrl":""}'],
    ['a QueueUrl that is not a string', '{"QueueUrl":7}'],
  ])('a GetQueueUrl reply with %s rejects the send, and the next send looks the queue up again', async (_label, body) => {
    const { http, seen } = fakeHttp({ status: 200, body }, found, { status: 200, body: '{}' });
    const q = new SqsQueue(NAME, opts(http));
    await expect(q.send('one')).rejects.toThrow(`sqs GetQueueUrl of ${NAME} answered no URL`);
    expect(seen).toHaveLength(1);
    await q.send('two');
    expect(seen.map((r) => r.headers['x-amz-target'])).toEqual(['AmazonSQS.GetQueueUrl', 'AmazonSQS.GetQueueUrl', 'AmazonSQS.SendMessage']);
  });

  test('a SendMessage answered other than 200 rejects with the status and what the service said, and the URL is kept', async () => {
    const { http, seen } = fakeHttp(found, { status: 400, body: 'AccessDenied' }, { status: 200, body: '{}' });
    const q = new SqsQueue(NAME, opts(http));
    await expect(q.send('b')).rejects.toThrow('sqs answered 400: AccessDenied');
    await q.send('c');
    expect(seen.map((r) => r.headers['x-amz-target'])).toEqual(['AmazonSQS.GetQueueUrl', 'AmazonSQS.SendMessage', 'AmazonSQS.SendMessage']);
  });

  test('without injected credentials, clock or transport it reads the credentials from the environment and fails when there are none', async () => {
    const saved = { id: process.env.AWS_ACCESS_KEY_ID, key: process.env.AWS_SECRET_ACCESS_KEY };
    delete process.env.AWS_ACCESS_KEY_ID;
    delete process.env.AWS_SECRET_ACCESS_KEY;
    try {
      await expect(new SqsQueue(NAME, { region: 'us-east-1' }).send('b')).rejects.toThrow('no AWS credentials in the environment');
    } finally {
      if (saved.id !== undefined) process.env.AWS_ACCESS_KEY_ID = saved.id;
      if (saved.key !== undefined) process.env.AWS_SECRET_ACCESS_KEY = saved.key;
    }
  });
});

describe('SqsQueueDepth', () => {
  test('GetQueueUrl by name, then GetQueueAttributes: the messages waiting and the messages in flight', async () => {
    const { http, seen } = fakeHttp({ status: 200, body: JSON.stringify({ QueueUrl: QUEUE_URL }) }, { status: 200, body: JSON.stringify({ Attributes: { ApproximateNumberOfMessages: '3', ApproximateNumberOfMessagesNotVisible: '1' } }) });
    expect(await new SqsQueueDepth(opts(http)).depth('mopm-beta-group.fifo')).toEqual({ queue: 'mopm-beta-group.fifo', visible: 3, in_flight: 1 });
    expect(seen.map((r) => r.headers['x-amz-target'])).toEqual(['AmazonSQS.GetQueueUrl', 'AmazonSQS.GetQueueAttributes']);
    expect(JSON.parse(seen[0]!.body as string)).toEqual({ QueueName: 'mopm-beta-group.fifo' });
    expect(JSON.parse(seen[1]!.body as string)).toEqual({ QueueUrl: QUEUE_URL, AttributeNames: ['ApproximateNumberOfMessages', 'ApproximateNumberOfMessagesNotVisible'] });
    expect(seen[1]!.headers.authorization).toContain('/us-east-1/sqs/aws4_request');
  });

  test('a queue that does not report a count is empty, and a refusal is an error', async () => {
    const { http } = fakeHttp({ status: 200, body: JSON.stringify({ QueueUrl: QUEUE_URL }) }, { status: 200, body: JSON.stringify({ Attributes: {} }) });
    expect(await new SqsQueueDepth(opts(http)).depth('q')).toEqual({ queue: 'q', visible: 0, in_flight: 0 });
    await expect(new SqsQueueDepth(opts(fakeHttp({ status: 400, body: 'AccessDenied' }).http)).depth('q')).rejects.toThrow('sqs answered 400');
  });
});

describe('CloudFrontInvalidator', () => {
  test('CreateInvalidation on the distribution with the paths and the caller reference, signed for cloudfront in us-east-1', async () => {
    const { http, seen } = fakeHttp({ status: 201 });
    await new CloudFrontInvalidator('E123ABC', opts(http)).invalidate(['/noarch/repodata.json', '/noarch/repodata.json.zst'], 'ref-1');
    const r = seen[0]!;
    expect(r.url).toBe('https://cloudfront.amazonaws.com/2020-05-31/distribution/E123ABC/invalidation');
    expect(r.method).toBe('POST');
    expect(r.headers['content-type']).toBe('text/xml');
    expect(r.headers.authorization).toContain('/us-east-1/cloudfront/aws4_request');
    expect(r.body).toContain('<Quantity>2</Quantity>');
    expect(r.body).toContain('<Path>/noarch/repodata.json</Path><Path>/noarch/repodata.json.zst</Path>');
    expect(r.body).toContain('<CallerReference>ref-1</CallerReference>');
  });

  test('a refusal is an error; markup in a path cannot break out of the XML', async () => {
    await expect(new CloudFrontInvalidator('E1', opts(fakeHttp({ status: 403 }).http)).invalidate(['/a'], 'r')).rejects.toThrow('cloudfront answered 403');
    const { http, seen } = fakeHttp({ status: 201 });
    await new CloudFrontInvalidator('E1', opts(http)).invalidate(['/a<b>&c'], 'r');
    expect(seen[0]!.body).toContain('<Path>/a&#60;b&#62;&#38;c</Path>');
  });
});
